import os
import sys
import torch
import torch.nn as nn
import torch.nn.functional as F
import coremltools as ct
from lightglue import SuperPoint, LightGlue
from lightglue.superpoint import simple_nms, sample_descriptors

IMG_H = 640
IMG_W = 480
NUM_KPTS = 512


class SuperPointFixedTopK(nn.Module):
    def __init__(self, sp: SuperPoint, num_kpts: int = NUM_KPTS):
        super().__init__()
        self.sp = sp
        self.num_kpts = num_kpts

    def forward(self, image: torch.Tensor):
        # image: (1, 1, H, W) in [0, 1]
        x = self.sp.relu(self.sp.conv1a(image))
        x = self.sp.relu(self.sp.conv1b(x))
        x = self.sp.pool(x)
        x = self.sp.relu(self.sp.conv2a(x))
        x = self.sp.relu(self.sp.conv2b(x))
        x = self.sp.pool(x)
        x = self.sp.relu(self.sp.conv3a(x))
        x = self.sp.relu(self.sp.conv3b(x))
        x = self.sp.pool(x)
        x = self.sp.relu(self.sp.conv4a(x))
        x = self.sp.relu(self.sp.conv4b(x))

        # Detector head
        cPa = self.sp.relu(self.sp.convPa(x))
        scores = self.sp.convPb(cPa)
        scores = F.softmax(scores, 1)[:, :-1]
        b, _, h, w = scores.shape
        scores = scores.permute(0, 2, 3, 1).reshape(b, h, w, 8, 8)
        scores = scores.permute(0, 1, 3, 2, 4).reshape(b, h * 8, w * 8)
        scores = simple_nms(scores, 4)

        # Zero out 4px border cleanly without dynamic indexing
        border_mask = torch.zeros_like(scores)
        border_mask[:, 4:-4, 4:-4] = 1.0
        scores = scores * border_mask

        # Fixed Top-K keypoints
        flat = scores.reshape(1, IMG_H * IMG_W)
        top_scores, top_idx = torch.topk(flat, k=self.num_kpts, dim=1, sorted=True)
        ys = (top_idx // IMG_W).to(torch.float32)
        xs = (top_idx % IMG_W).to(torch.float32)
        keypoints = torch.stack([xs, ys], dim=-1)  # (1, K, 2)

        # Descriptor head
        cDa = self.sp.relu(self.sp.convDa(x))
        descriptors = self.sp.convDb(cDa)
        descriptors = F.normalize(descriptors, p=2, dim=1)

        # Sample descriptors at keypoints using bilinear grid_sample
        s = 8.0
        kpts_norm = keypoints - s / 2.0 + 0.5
        scale = torch.tensor([[(w * s - s / 2.0 - 0.5), (h * s - s / 2.0 - 0.5)]], dtype=torch.float32)
        kpts_grid = (kpts_norm / scale) * 2.0 - 1.0
        sampled = F.grid_sample(
            descriptors,
            kpts_grid.view(1, 1, self.num_kpts, 2),
            mode="bilinear",
            align_corners=True,
        )
        sampled = F.normalize(sampled.reshape(1, 256, self.num_kpts), p=2, dim=1)
        sampled = sampled.transpose(1, 2)  # (1, K, 256)

        return keypoints, top_scores, sampled


class LightGlueStatic(nn.Module):
    def __init__(self, lg: LightGlue):
        super().__init__()
        self.lg = lg

    def forward(
        self,
        kpts0: torch.Tensor,
        kpts1: torch.Tensor,
        desc0: torch.Tensor,
        desc1: torch.Tensor,
    ):
        # kpts0, kpts1: (1, K, 2) normalized in [-1, 1]
        # desc0, desc1: (1, K, 256)
        d0 = self.lg.input_proj(desc0)
        d1 = self.lg.input_proj(desc1)

        encoding0 = self.lg.posenc(kpts0)
        encoding1 = self.lg.posenc(kpts1)

        for i in range(self.lg.conf.n_layers):
            d0, d1 = self.lg.transformers[i](d0, d1, encoding0, encoding1)

        scores, _ = self.lg.log_assignment[-1](d0, d1)
        # Return (1, K, K) core assignment log-probabilities (excluding dustbin row/col)
        return scores[:, :-1, :-1]


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "coreml_out"
    os.makedirs(out_dir, exist_ok=True)

    print("Loading official ETH-CVG SuperPoint & LightGlue weights...")
    sp_base = SuperPoint(max_num_keypoints=NUM_KPTS).eval()
    lg_base = LightGlue(
        features="superpoint",
        depth_confidence=-1,
        width_confidence=-1,
        flash=False,
    ).eval()

    sp_mod = SuperPointFixedTopK(sp_base, NUM_KPTS).eval()
    lg_mod = LightGlueStatic(lg_base).eval()

    with torch.no_grad():
        dummy_img = torch.rand(1, 1, IMG_H, IMG_W, dtype=torch.float32)
        kpts, sc, desc = sp_mod(dummy_img)
        print("SuperPoint test output shapes:", kpts.shape, sc.shape, desc.shape)

        print("Tracing SuperPoint...")
        sp_traced = torch.jit.trace(sp_mod, dummy_img)
        sp_ml = ct.convert(
            sp_traced,
            convert_to="mlprogram",
            minimum_deployment_target=ct.target.iOS16,
            compute_precision=ct.precision.FLOAT16,
            inputs=[ct.TensorType(name="image", shape=(1, 1, IMG_H, IMG_W))],
            outputs=[
                ct.TensorType(name="keypoints"),
                ct.TensorType(name="scores"),
                ct.TensorType(name="descriptors"),
            ],
        )
        sp_path = os.path.join(out_dir, "SuperPoint.mlpackage")
        sp_ml.save(sp_path)
        print("Saved:", sp_path)

        dummy_k0 = torch.rand(1, NUM_KPTS, 2, dtype=torch.float32) * 2.0 - 1.0
        dummy_k1 = torch.rand(1, NUM_KPTS, 2, dtype=torch.float32) * 2.0 - 1.0
        dummy_d0 = F.normalize(torch.randn(1, NUM_KPTS, 256, dtype=torch.float32), dim=-1)
        dummy_d1 = F.normalize(torch.randn(1, NUM_KPTS, 256, dtype=torch.float32), dim=-1)

        out_scores = lg_mod(dummy_k0, dummy_k1, dummy_d0, dummy_d1)
        print("LightGlue test output shape:", out_scores.shape)

        print("Tracing LightGlue...")
        lg_traced = torch.jit.trace(lg_mod, (dummy_k0, dummy_k1, dummy_d0, dummy_d1))
        lg_ml = ct.convert(
            lg_traced,
            convert_to="mlprogram",
            minimum_deployment_target=ct.target.iOS16,
            compute_precision=ct.precision.FLOAT16,
            inputs=[
                ct.TensorType(name="kpts0", shape=(1, NUM_KPTS, 2)),
                ct.TensorType(name="kpts1", shape=(1, NUM_KPTS, 2)),
                ct.TensorType(name="desc0", shape=(1, NUM_KPTS, 256)),
                ct.TensorType(name="desc1", shape=(1, NUM_KPTS, 256)),
            ],
            outputs=[
                ct.TensorType(name="scores"),
            ],
        )
        lg_path = os.path.join(out_dir, "LightGlue.mlpackage")
        lg_ml.save(lg_path)
        print("Saved:", lg_path)


if __name__ == "__main__":
    main()
