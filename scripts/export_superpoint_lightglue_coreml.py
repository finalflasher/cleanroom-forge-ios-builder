import os
import sys
import torch
import torch.nn as nn
import torch.nn.functional as F
import coremltools as ct
from lightglue import SuperPoint, LightGlue

IMG_H = 640
IMG_W = 480
NUM_KPTS = 512


def simple_nms_4d(scores_4d: torch.Tensor, nms_radius: int = 4) -> torch.Tensor:
    """CoreML-safe pure-float 4D (N, 1, H, W) Non-Maximum Suppression (zero bitwise ops)."""
    k = nms_radius * 2 + 1
    max_mask = (scores_4d == F.max_pool2d(scores_4d, kernel_size=k, stride=1, padding=nms_radius)).float()
    for _ in range(2):
        supp_mask = (F.max_pool2d(max_mask, kernel_size=k, stride=1, padding=nms_radius) > 0.0).float()
        keep_mask = 1.0 - supp_mask
        supp_scores = scores_4d * keep_mask
        new_max = (supp_scores == F.max_pool2d(supp_scores, kernel_size=k, stride=1, padding=nms_radius)).float()
        max_mask = torch.clamp(max_mask + new_max * keep_mask, 0.0, 1.0)
    return scores_4d * max_mask


class SuperPointFixedTopK(nn.Module):
    def __init__(self, sp: SuperPoint, num_kpts: int = NUM_KPTS):
        super().__init__()
        self.sp = sp
        self.num_kpts = num_kpts
        mask = torch.zeros(1, 1, IMG_H, IMG_W, dtype=torch.float32)
        mask[:, :, 4:-4, 4:-4] = 1.0
        self.register_buffer("border_mask", mask)
        h_grid = IMG_H // 8
        w_grid = IMG_W // 8
        s = 8.0
        scale = torch.tensor([[(w_grid * s - s / 2.0 - 0.5), (h_grid * s - s / 2.0 - 0.5)]], dtype=torch.float32)
        self.register_buffer("grid_scale", scale)

    def forward(self, image: torch.Tensor):
        # image: (1, 1, 640, 480) in [0, 1]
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

        # Detector head (strictly 4D for CoreML max_pool2d)
        cPa = self.sp.relu(self.sp.convPa(x))
        scores = self.sp.convPb(cPa)
        scores = F.softmax(scores, 1)[:, :-1]
        scores = scores.permute(0, 2, 3, 1).reshape(1, IMG_H // 8, IMG_W // 8, 8, 8)
        scores = scores.permute(0, 1, 3, 2, 4).reshape(1, 1, IMG_H, IMG_W)
        scores = simple_nms_4d(scores, 4)
        scores = scores * self.border_mask

        # Fixed Top-K keypoints using pure float arithmetic
        flat = scores.reshape(1, IMG_H * IMG_W)
        top_scores, top_idx = torch.topk(flat, k=self.num_kpts, dim=1, sorted=True)
        idx_f = top_idx.to(torch.float32)
        ys = torch.floor(idx_f / float(IMG_W))
        xs = idx_f - ys * float(IMG_W)
        keypoints = torch.stack([xs, ys], dim=-1)  # (1, K, 2)

        # Descriptor head
        cDa = self.sp.relu(self.sp.convDa(x))
        descriptors = self.sp.convDb(cDa)
        descriptors = F.normalize(descriptors, p=2, dim=1)

        # Sample descriptors at keypoints using bilinear grid_sample
        kpts_norm = keypoints - 3.5
        kpts_grid = (kpts_norm / self.grid_scale) * 2.0 - 1.0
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
        d0 = self.lg.input_proj(desc0)
        d1 = self.lg.input_proj(desc1)

        encoding0 = self.lg.posenc(kpts0)
        encoding1 = self.lg.posenc(kpts1)

        for i in range(self.lg.conf.n_layers):
            d0, d1 = self.lg.transformers[i](d0, d1, encoding0, encoding1)

        la = self.lg.log_assignment[-1]
        m0, m1 = la.final_proj(d0), la.final_proj(d1)
        scale = float(m0.shape[-1]) ** 0.25
        m0 = m0 / scale
        m1 = m1 / scale
        sim = torch.matmul(m0, m1.transpose(1, 2))
        z0 = torch.log(torch.sigmoid(la.matchability(d0)) + 1e-7)
        z1 = torch.log(torch.sigmoid(la.matchability(d1)) + 1e-7).transpose(1, 2)
        scores0 = F.log_softmax(sim, dim=2)
        scores1 = F.log_softmax(sim, dim=1)
        return scores0 + scores1 + z0 + z1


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
