#!/usr/bin/env python3
"""Convert a BiRefNet-family checkpoint (BiRefNet, RMBG-2.0) to a Core ML package
Hierogram's Load Model... accepts as a Subject engine.

The user runs this on weights they downloaded themselves; the app never fetches them.

  python3 convert-birefnet-coreml.py --src ~/Downloads/RMBG-2.0 --out RMBG-2.0.mlpackage --check photo.jpg

Contract (same as the bundled BiRefNet HD):
  input  "image"       Float32 1x3x1024x1024, RGB, ImageNet-normalized
  output "mask_logits" Float32 1x1x1024x1024, foreground logits (sigmoid -> alpha)

Environment: python3.12 -m venv .venv && source .venv/bin/activate
  pip install "torch==2.7.*" "torchvision==0.22.*" "coremltools==9.*" "transformers<5" timm einops kornia pillow numpy

Needs Python 3.12, torch 2.7, torchvision 0.22, coremltools 9, transformers<5, timm, einops, kornia, pillow.
"""
import argparse, sys
import numpy as np
import torch
import torch.nn.functional as F

SIZE = 1024
MEAN = np.array([0.485, 0.456, 0.406], np.float32)
STD = np.array([0.229, 0.224, 0.225], np.float32)


def deform_conv2d(input, offset, weight, bias=None, stride=(1, 1), padding=(0, 0), dilation=(1, 1), mask=None):
    """Pure-torch torchvision.ops.deform_conv2d (one offset group), built on grid_sample,
    because Core ML has no deformable-conv op. Accumulates per kernel tap to keep memory flat."""
    sh, sw = (stride, stride) if isinstance(stride, int) else stride
    ph, pw = (padding, padding) if isinstance(padding, int) else padding
    dh, dw = (dilation, dilation) if isinstance(dilation, int) else dilation
    B, C, H, W = input.shape
    O, _, kh, kw = weight.shape
    Ho, Wo = offset.shape[2], offset.shape[3]
    ys = (torch.arange(Ho, dtype=input.dtype) * sh - ph).view(1, Ho, 1)
    xs = (torch.arange(Wo, dtype=input.dtype) * sw - pw).view(1, 1, Wo)
    out = None
    for i in range(kh):
        for j in range(kw):
            k = i * kw + j
            y = ys + i * dh + offset[:, 2 * k]
            x = xs + j * dw + offset[:, 2 * k + 1]
            grid = torch.stack((2 * x / max(W - 1, 1) - 1, 2 * y / max(H - 1, 1) - 1), dim=-1)
            s = F.grid_sample(input, grid, mode='bilinear', padding_mode='zeros', align_corners=True)
            if mask is not None:
                s = s * mask[:, k:k + 1]
            t = F.conv2d(s, weight[:, :, i:i + 1, j:j + 1])
            out = t if out is None else out + t
    return out if bias is None else out + bias.view(1, O, 1, 1)


class Logits(torch.nn.Module):
    def __init__(self, net):
        super().__init__()
        self.net = net

    def forward(self, image):
        return self.net(image)[-1]


def load(src):
    from transformers import AutoModelForImageSegmentation
    net = AutoModelForImageSegmentation.from_pretrained(src, trust_remote_code=True).float().eval()
    return net


def prep(path):
    from PIL import Image
    im = Image.open(path).convert('RGB').resize((SIZE, SIZE), Image.BILINEAR)
    a = (np.asarray(im, np.float32) / 255 - MEAN) / STD
    return a.transpose(2, 0, 1)[None].copy()


def iou(a, b):
    a, b = a > 0, b > 0
    return (a & b).sum() / max((a | b).sum(), 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--src', required=True, help='local folder (or Hugging Face id) with config.json, birefnet.py, model.safetensors')
    ap.add_argument('--out', required=True)
    ap.add_argument('--check', help='photo to compare PyTorch vs Core ML on')
    ap.add_argument('--fp32', action='store_true', help='FP32 compute (slower, for debugging FP16 issues)')
    a = ap.parse_args()

    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    from coremltools.converters.mil.frontend.torch.torch_op_registry import register_torch_op
    from coremltools.converters.mil.frontend.torch.ops import _get_inputs

    # coremltools 9 calls int() on 1-element const arrays (Swin window padding); numpy 2 refuses.
    @register_torch_op(torch_alias=['int'], override=True)
    def _int(context, node):
        x = _get_inputs(context, node, expected=1)[0]
        if x.can_be_folded_to_const():
            res = mb.const(val=np.int32(np.asarray(x.val).reshape(-1)[0]), name=node.name)
        else:
            res = mb.cast(x=mb.squeeze(x=x) if len(x.shape) else x, dtype='int32', name=node.name)
        context.add(res, node.name)

    net = load(a.src)
    mod = sys.modules[type(net).__module__]
    x = torch.from_numpy(prep(a.check)) if a.check else torch.randn(1, 3, SIZE, SIZE)
    with torch.no_grad():
        ref = Logits(net)(x).numpy() if a.check else None  # torchvision op, the ground truth
        mod.deform_conv2d = deform_conv2d
        if a.check:
            pat = Logits(net)(x).numpy()
            print(f'patched torch vs torchvision: max|d| {np.abs(pat - ref).max():.4f}  IoU {iou(pat, ref):.5f}')
        traced = torch.jit.trace(Logits(net), x, check_trace=False)
    ml = ct.convert(traced, inputs=[ct.TensorType(name='image', shape=(1, 3, SIZE, SIZE), dtype=np.float32)],
                    outputs=[ct.TensorType(name='mask_logits', dtype=np.float32)],
                    convert_to='mlprogram', minimum_deployment_target=ct.target.macOS14,
                    compute_precision=ct.precision.FLOAT32 if a.fp32 else ct.precision.FLOAT16)
    ml.input_description['image'] = 'Float32 NCHW 1x3x1024x1024, externally ImageNet-normalized RGB'
    ml.output_description['mask_logits'] = 'Float32 foreground logits, shape 1x1x1024x1024'
    ml.save(a.out)
    print('saved', a.out)
    if a.check:
        got = ct.models.MLModel(a.out, compute_units=ct.ComputeUnit.ALL).predict({'image': x.numpy()})['mask_logits']
        print(f'Core ML vs torchvision: IoU {iou(got, ref):.5f}  mean|alpha d| {np.abs(1/(1+np.exp(-got)) - 1/(1+np.exp(-ref))).mean():.5f}')
        assert iou(got, ref) > 0.98, 'Core ML mask drifted from PyTorch'


if __name__ == '__main__':
    main()
