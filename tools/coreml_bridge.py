"""ONNX -> Torch bridge additions for dynamically quantized SigLIP.

Integer-valued float32 tensors retain ONNX quantization boundaries. Accumulation
uses int32 chunks. The bridge is diagnostic; final Core ML must pass real parity.
No weights are downloaded or substituted, and no quantization node is removed.
"""


_registered = False


def register_quantized_ops():
    global _registered
    if _registered:
        return
    _registered = True
    import torch
    from torch import nn
    from torch.nn import functional as F
    from onnx2torch.node_converters.registry import add_converter
    from onnx2torch.utils.common import OperationConverterResult, onnx_mapping_from_node

    class DynamicQuantize(nn.Module):
        def forward(self, x):
            minimum = torch.minimum(torch.amin(x.flatten(), dim=0, keepdim=True), torch.tensor([0.], dtype=x.dtype))
            maximum = torch.maximum(torch.amax(x.flatten(), dim=0, keepdim=True), torch.tensor([0.], dtype=x.dtype))
            scale = (maximum - minimum) / 255
            scale = torch.where(scale == 0, torch.tensor([1.], dtype=x.dtype), scale)
            zero = torch.clamp(torch.round(-minimum / scale), 0, 255)
            return torch.clamp(torch.round(x / scale) + zero, 0, 255), scale.reshape(()), zero.reshape(())

    class Dequantize(nn.Module):
        def __init__(self, axis):
            super().__init__()
            self.axis = axis

        def forward(self, x, scale, zero=None):
            if scale.numel() > 1:
                shape = [1] * x.dim()
                shape[self.axis] = -1
                scale = scale.reshape(shape)
                if zero is not None:
                    zero = zero.reshape(shape)
            values = x.float()
            if zero is not None:
                values = values - zero.float()
            return values * scale

    class IntegerMatmul(nn.Module):
        def forward(self, a, b, a_zero=None, b_zero=None):
            a, b = a.float(), b.float()
            if a_zero is not None:
                a = a - a_zero.float()
            if b_zero is not None:
                b = b - b_zero.float()
            # Each chunk sums at most 128 products of integer-valued floats
            # bounded by 255*255: exactly representable in float32. Accumulate
            # chunks in int32 before the graph's explicit Cast, avoiding float32
            # loss of integer low bits in wide feed-forward projections.
            total = None
            for start in range(0, a.shape[-1], 128):
                partial = torch.matmul(a[..., start:start + 128], b[..., start:start + 128, :]).to(torch.int32)
                total = partial if total is None else total + partial
            return total

    class IntegerConv(nn.Module):
        def __init__(self, attrs):
            super().__init__()
            pads = attrs.get("pads", [0, 0, 0, 0])
            if pads[:2] != pads[2:] or attrs.get("auto_pad", "NOTSET") not in ("NOTSET", "VALID"):
                raise ValueError("ConvInteger requires symmetric explicit padding")
            self.padding = tuple(pads[:2])
            self.stride = tuple(attrs.get("strides", [1, 1]))
            self.dilation = tuple(attrs.get("dilations", [1, 1]))
            self.groups = attrs.get("group", 1)

        def forward(self, x, weight, x_zero=None, weight_zero=None):
            x, weight = x.float(), weight.float()
            if x_zero is not None:
                x = x - x_zero.float()
            if weight_zero is not None:
                weight = weight - weight_zero.float().reshape(-1, 1, 1, 1)
            return F.conv2d(x, weight, stride=self.stride, padding=self.padding,
                            dilation=self.dilation, groups=self.groups)

    for name, version, factory in [
        ("DequantizeLinear", 10, lambda node: Dequantize(node.attributes.get("axis", 1))),
        ("DequantizeLinear", 13, lambda node: Dequantize(node.attributes.get("axis", 1))),
        ("DynamicQuantizeLinear", 11, lambda node: DynamicQuantize()),
        ("MatMulInteger", 10, lambda node: IntegerMatmul()),
        ("ConvInteger", 10, lambda node: IntegerConv(node.attributes)),
    ]:
        def converter(node, graph, factory=factory):
            return OperationConverterResult(torch_module=factory(node), onnx_mapping=onnx_mapping_from_node(node))
        add_converter(name, version)(converter)


def trace_onnx(path, role, shape, example, output_index):
    import onnx
    import torch
    from onnxsim import simplify
    from onnx2torch import convert

    register_quantized_ops()
    graph = onnx.load(path)
    input_name = graph.graph.input[0].name
    # Freeze all shape/control-flow operations at batch=1 and the exact backend
    # resolution, including DINO's interpolated positional embeddings at 672px.
    graph, valid = simplify(graph, overwrite_input_shapes={input_name: shape})
    if not valid:
        raise RuntimeError("ONNX shape specialization failed validation")
    bridge = convert(graph).eval()

    class SelectedOutput(torch.nn.Module):
        def __init__(self):
            super().__init__()
            self.network = bridge

        def forward(self, x):
            values = self.network(x)
            if isinstance(values, (tuple, list)):
                values = values[output_index]
            values = values.flatten()
            return values[:768] if role == "dino" else values

    module = SelectedOutput().eval()
    with torch.no_grad():
        return torch.jit.trace(module, torch.from_numpy(example.copy()), check_trace=False, strict=False)
