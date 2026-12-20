import sys, json, torch
sys.path.insert(0, '/tmp/da3/code/src')
from safetensors.torch import load_file
from depth_anything_3.cfg import create_object
from omegaconf import OmegaConf

cfg = json.load(open('/tmp/da3/config.json'))['config']
net = create_object(OmegaConf.create(cfg))
sd = load_file('/tmp/da3/model.safetensors')
sd = {k[len('model.'):]: v for k, v in sd.items()}
missing, unexpected = net.load_state_dict(sd, strict=False)
print('missing', missing)
print('unexpected', unexpected)
net.eval()
# fold bicubic pos-embed for fixed 504 (36x36 patches) into constant
with torch.no_grad():
    vt = net.backbone.pretrained
    dummy = torch.zeros(1, 36*36+1, vt.pos_embed.shape[-1])
    folded = vt.interpolate_pos_encoding(dummy, 504, 504)
    print('pos_embed', tuple(vt.pos_embed.shape), '->', tuple(folded.shape))
    vt.pos_embed = torch.nn.Parameter(folded, requires_grad=False)

class Wrapper(torch.nn.Module):
    def __init__(self, net):
        super().__init__()
        self.backbone = net.backbone
        self.head = net.head
        self.register_buffer('mean', torch.tensor([0.485,0.456,0.406]).view(1,3,1,1))
        self.register_buffer('std', torch.tensor([0.229,0.224,0.225]).view(1,3,1,1))
    def forward(self, x):
        # x: [1,3,504,504] raw [0,1]
        x = (x - self.mean) / self.std
        feats, _ = self.backbone(x[:, None])
        out = self.head(feats, 504, 504, patch_start_idx=0)
        depth = out['depth']  # [1,1,504,504] relative depth, larger = farther
        depth = depth.reshape(1, 504, 504)
        return 1.0 / depth.clamp(min=1e-4)  # inverse, larger = nearer

# replace cartesian_prod with traceable ops (same values)
from depth_anything_3.model.dinov2.layers.rope import PositionGetter
def _pg_call(self, batch_size, height, width, device):
    y = torch.arange(height, device=device).view(-1, 1).expand(height, width).reshape(-1)
    x = torch.arange(width, device=device).view(1, -1).expand(height, width).reshape(-1)
    pos = torch.stack([y, x], dim=1)
    return pos.view(1, height * width, 2).expand(batch_size, -1, -1).clone()
PositionGetter.__call__ = _pg_call

# fold head UV pos-embed (meshgrid) into per-shape constants
from depth_anything_3.model.dualdpt import DualDPT
_orig_add = DualDPT._add_pos_embed
_pe_cache = {}
def _add_const(self, x, W, H, ratio=0.1):
    key = (tuple(int(d) for d in x.shape), W, H, ratio)
    if key not in _pe_cache:
        with torch.no_grad():
            _pe_cache[key] = _orig_add(self, torch.zeros_like(x), W, H, ratio)
    return x + _pe_cache[key]
DualDPT._add_pos_embed = _add_const

w = Wrapper(net).eval()

if '--test' in sys.argv:
    from PIL import Image
    import numpy as np
    for path in sys.argv[sys.argv.index('--test')+1:]:
        im = Image.open(path).convert('RGB').resize((504,504))
        x = torch.from_numpy(np.asarray(im).astype('float32')/255.).permute(2,0,1)[None]
        with torch.no_grad():
            inv = w(x)[0].numpy()
        print(path, 'inv min/med/max', float(inv.min()), float(np.median(inv)), float(inv.max()))
        # quadrants + center
        print(' center', float(inv[200:300,200:300].mean()),
              'top', float(inv[:100].mean()), 'bottom', float(inv[-100:].mean()),
              'left', float(inv[:,:100].mean()), 'right', float(inv[:,-100:].mean()))
    sys.exit(0)

# trace + convert FP16
example = torch.rand(1,3,504,504)
with torch.no_grad():
    _ = w(example)  # warm RoPE position cache so trace has constants
    traced = torch.jit.trace(w, example, check_trace=False)
import coremltools as ct
mlmodel = ct.convert(
    traced,
    inputs=[ct.ImageType(name='image', shape=(1,3,504,504), scale=1/255.0, color_layout=ct.colorlayout.RGB)],
    outputs=[ct.TensorType(name='depth_inv')],
    minimum_deployment_target=ct.target.iOS18,
    compute_precision=ct.precision.FLOAT16,
    convert_to='mlprogram',
)
mlmodel.short_description = 'DA3-Small relative inverse depth (larger=nearer), Apache-2.0 ByteDance-Seed'
mlmodel.author = 'ByteDance-Seed Depth-Anything-3 (converted)'
mlmodel.save('/tmp/da3/DepthAnythingV3Small.mlpackage')
print('saved')
