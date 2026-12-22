#!/usr/bin/env python3
"""
Export official XFeat (CVPR 2024, Apache-2.0) to an ANE-optimized FP16 CoreML .mlpackage.
Input:  image (1, 1, 640, 480) float32 grayscale in [0, 1]
Output:
  - feats:     (1, 64, 80, 60) L2-normalized dense local descriptors
  - score_map: (1, 1, 640, 480) NMS-filtered keypoint * reliability score map
"""
import os
import sys
import urllib.request
import torch
import torch.nn as nn
import torch.nn.functional as F
import coremltools as ct

IMG_H = 640
IMG_W = 480
WEIGHTS_URL = "https://github.com/verlab/accelerated_features/raw/main/weights/xfeat.pt"


class BasicLayer(nn.Module):
    def __init__(self, in_channels, out_channels, kernel_size=3, stride=1, padding=1, dilation=1, bias=False):
        super().__init__()
        self.layer = nn.Sequential(
            nn.Conv2d(in_channels, out_channels, kernel_size, padding=padding, stride=stride, dilation=dilation, bias=bias),
            nn.BatchNorm2d(out_channels, affine=False),
            nn.ReLU(inplace=True),
        )

    def forward(self, x):
        return self.layer(x)


class XFeatModel(nn.Module):
    def __init__(self):
        super().__init__()
        self.norm = nn.InstanceNorm2d(1)
        self.skip1 = nn.Sequential(
            nn.AvgPool2d(4, stride=4),
            nn.Conv2d(1, 24, 1, stride=1, padding=0),
        )
        self.block1 = nn.Sequential(
            BasicLayer(1, 4, stride=1),
            BasicLayer(4, 8, stride=2),
            BasicLayer(8, 8, stride=1),
            BasicLayer(8, 24, stride=2),
        )
        self.block2 = nn.Sequential(
            BasicLayer(24, 24, stride=1),
            BasicLayer(24, 24, stride=1),
        )
        self.block3 = nn.Sequential(
            BasicLayer(24, 64, stride=2),
            BasicLayer(64, 64, stride=1),
            BasicLayer(64, 64, 1, padding=0),
        )
        self.block4 = nn.Sequential(
            BasicLayer(64, 64, stride=2),
            BasicLayer(64, 64, stride=1),
            BasicLayer(64, 64, stride=1),
        )
        self.block5 = nn.Sequential(
            BasicLayer(64, 128, stride=2),
            BasicLayer(128, 128, stride=1),
            BasicLayer(128, 128, stride=1),
            BasicLayer(128, 64, 1, padding=0),
        )
        self.block_fusion = nn.Sequential(
            BasicLayer(64, 64, stride=1),
            BasicLayer(64, 64, stride=1),
            nn.Conv2d(64, 64, 1, padding=0),
        )
        self.heatmap_head = nn.Sequential(
            BasicLayer(64, 64, 1, padding=0),
            BasicLayer(64, 64, 1, padding=0),
            nn.Conv2d(64, 1, 1),
            nn.Sigmoid(),
        )
        self.keypoint_head = nn.Sequential(
            BasicLayer(64, 64, 1, padding=0),
            BasicLayer(64, 64, 1, padding=0),
            BasicLayer(64, 64, 1, padding=0),
            nn.Conv2d(64, 65, 1),
        )
        self.fine_matcher = nn.Sequential(
            nn.Linear(128, 512),
            nn.BatchNorm1d(512, affine=False),
            nn.ReLU(inplace=True),
            nn.Linear(512, 512),
            nn.BatchNorm1d(512, affine=False),
            nn.ReLU(inplace=True),
            nn.Linear(512, 512),
            nn.BatchNorm1d(512, affine=False),
            nn.ReLU(inplace=True),
            nn.Linear(512, 512),
            nn.BatchNorm1d(512, affine=False),
            nn.ReLU(inplace=True),
            nn.Linear(512, 64),
        )

    def _unfold2d_coreml(self, x):
        # Equivalent to x.unfold(2, 8, 8).unfold(3, 8, 8) using pure reshape+permute for CoreML ANE
        # x: (1, 1, 640, 480) -> (1, 64, 80, 60)
        b, c, h, w = x.shape
        x = x.reshape(b, c, h // 8, 8, w // 8, 8)
        x = x.permute(0, 1, 3, 5, 2, 4).contiguous()
        return x.reshape(b, c * 64, h // 8, w // 8)

    def forward(self, x):
        # Manual InstanceNorm2d over spatial dims (H, W) for 100% CoreML compatibility
        mean = x.mean(dim=(2, 3), keepdim=True)
        var = ((x - mean) ** 2).mean(dim=(2, 3), keepdim=True)
        x_norm = (x - mean) / torch.sqrt(var + 1e-5)

        x1 = self.block1(x_norm)
        x2 = self.block2(x1 + self.skip1(x_norm))
        x3 = self.block3(x2)
        x4 = self.block4(x3)
        x5 = self.block5(x4)

        x4_up = F.interpolate(x4, size=(IMG_H // 8, IMG_W // 8), mode="bilinear", align_corners=False)
        x5_up = F.interpolate(x5, size=(IMG_H // 8, IMG_W // 8), mode="bilinear", align_corners=False)
        feats = self.block_fusion(x3 + x4_up + x5_up)
        feats_norm = F.normalize(feats, p=2, dim=1)

        heatmap = self.heatmap_head(feats)  # (1, 1, 80, 60)
        kpt_logits = self.keypoint_head(self._unfold2d_coreml(x_norm))  # (1, 65, 80, 60)
        kpt_probs = F.softmax(kpt_logits, dim=1)[:, :64, :, :]  # (1, 64, 80, 60)
        # Pixel shuffle (1, 64, 80, 60) -> (1, 1, 640, 480)
        kpt_map = kpt_probs.reshape(1, 8, 8, IMG_H // 8, IMG_W // 8)
        kpt_map = kpt_map.permute(0, 3, 1, 4, 2).contiguous().reshape(1, 1, IMG_H, IMG_W)

        rel_up = F.interpolate(heatmap, size=(IMG_H, IMG_W), mode="bilinear", align_corners=False)
        score_map = kpt_map * rel_up

        # 5x5 NMS directly on ANE
        max_pool = F.max_pool2d(score_map, kernel_size=5, stride=1, padding=2)
        nms_mask = (score_map >= max_pool).float()
        score_nms = score_map * nms_mask
        return feats_norm, score_nms


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "Resources"
    os.makedirs(out_dir, exist_ok=True)
    weights_path = os.path.join(out_dir, "xfeat.pt")

    if not os.path.exists(weights_path):
        print(f"Downloading XFeat weights from {WEIGHTS_URL} ...")
        req = urllib.request.Request(WEIGHTS_URL, headers={"User-Agent": "Orbis-CI/1.0"})
        with urllib.request.urlopen(req, timeout=60) as r, open(weights_path, "wb") as f:
            f.write(r.read())

    model = XFeatModel().eval()
    state = torch.load(weights_path, map_location="cpu", weights_only=True)
    missing, unexpected = model.load_state_dict(state, strict=False)
    print(f"Loaded XFeat weights: missing={len(missing)}, unexpected={len(unexpected)}")

    dummy = torch.rand(1, 1, IMG_H, IMG_W, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(model, dummy)

    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="image", shape=(1, 1, IMG_H, IMG_W))],
        outputs=[
            ct.TensorType(name="feats"),
            ct.TensorType(name="score_map"),
        ],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.author = "VERLab (CVPR 2024) / Orbis iOS"
    mlmodel.short_description = "XFeat offline neural keypoint & 64-D descriptor extractor (ANE FP16)"
    pkg_path = os.path.join(out_dir, "XFeat.mlpackage")
    mlmodel.save(pkg_path)
    if os.path.exists(weights_path):
        os.remove(weights_path)
    print(f"Saved {pkg_path} successfully!")


if __name__ == "__main__":
    main()
