#!/usr/bin/env python3
"""Regenerate the bundled 12-second encoder from the pinned Nano Core ML export.

Run with Python 3.12 and coremltools 9.0. Pass the original q8 encoder
.mlpackage from FluidInference/cohere-transcribe-2.0-nano-coreml at
dc066bf4cafdb54044d0584666a125deb5859087.
"""
import argparse
import copy
import hashlib
import shutil
from pathlib import Path
import tempfile

import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.libmilstoragepython import _BlobStorageReader, _BlobStorageWriter
import numpy as np

def dims(tensor_type):
    return [d.constant.size for d in tensor_type.dimensions]

def change_type(tensor_type, lengths):
    for dimension in tensor_type.dimensions:
        if dimension.HasField("constant"):
            dimension.constant.size = lengths.get(dimension.constant.size, dimension.constant.size)

def shorten(source, output, frames):
    assert 8 <= frames < 3500 and frames % 8 == 0
    lengths = {3500: frames, 1750: frames // 2, 875: frames // 4, 438: frames // 8}
    spec = ct.utils.load_spec(str(source))
    function = spec.mlProgram.functions["main"]
    block = function.block_specializations[function.opset]
    weights = source / "Data/com.apple.CoreML/weights/weight.bin"

    with tempfile.TemporaryDirectory() as working:
        artifacts = Path(working)
        shutil.copyfile(weights, artifacts / "weight.bin")
        reader = _BlobStorageReader(str(weights))
        writer = _BlobStorageWriter(str(artifacts / "short-window.bin"))
        index_names = {"var_92", "var_155_promoted_to_fp16", "var_182_promoted_to_fp16",
                       "var_226_promoted_to_fp16", "out_idx_promoted_to_fp16"}
        rotary_names = {"cos_5_to_fp16_quantized", "sin_5_to_fp16_quantized"}
        cropped = set()
        for parameter in function.inputs:
            change_type(parameter.type.tensorType, lengths)
        for op in block.operations:
            assert not op.blocks
            name = op.outputs[0].name
            for value in op.attributes.values():
                shape = dims(value.type.tensorType)
                axes = [i for i, size in enumerate(shape) if size in lengths]
                array = value.immediateValue.tensor
                if axes:
                    # Only the arange buffers and the precomputed RoPE lookup tables
                    # carry a time axis. Crop the original bytes instead of recomputing.
                    assert len(axes) == 1 and name in index_names | rotary_names, (name, shape)
                    axis = axes[0]
                    take = tuple(slice(0, lengths[size]) if i == axis else slice(None)
                                 for i, size in enumerate(shape))
                    if value.HasField("blobFileValue"):
                        blob = value.blobFileValue
                        if name in rotary_names:
                            read, write = reader.read_int8_data, writer.write_int8_data
                        else:
                            read, write = reader.read_fp16_data, writer.write_fp16_data
                        sliced = read(blob.offset).reshape(shape)[take]
                        blob.offset = write(np.ascontiguousarray(sliced).ravel())
                        blob.fileName = "@model_path/weights/short-window.bin"
                    else:
                        assert name == "var_92"
                        del array.ints.values[lengths[shape[axis]]:]
                    change_type(value.type.tensorType, lengths)
                    cropped.add(name)
                elif op.type == "const" and array.HasField("ints"):
                    # Fixed reshape and slice index vectors also name the old lengths.
                    numbers = array.ints.values
                    for i, number in enumerate(numbers):
                        numbers[i] = lengths.get(number, number)
            for variable in op.outputs:
                change_type(variable.type.tensorType, lengths)
        assert cropped == index_names | rotary_names, cropped
        for feature in list(spec.description.input) + list(spec.description.output):
            shape = feature.type.multiArrayType.shape
            for i, dimension in enumerate(shape):
                shape[i] = lengths.get(dimension, dimension)
        del writer
        ct.models.MLModel(spec, weights_dir=str(artifacts), skip_model_load=True).save(str(output))

def function(spec):
    f = spec.mlProgram.functions["main"]
    return f, f.block_specializations[f.opset]

def convert(template):
    return ct.convert(template, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
                      compute_precision=ct.precision.FLOAT32, pass_pipeline=ct.PassPipeline.EMPTY,
                      skip_model_load=True).get_spec()

@mb.program(input_specs=[mb.TensorSpec(shape=(1,128,3500), dtype=ct.converters.mil.mil.types.fp32)],
            opset_version=ct.target.macOS14)
def slice_input(input_features):
    return mb.slice_by_index(x=input_features, begin=[0,0,0], end=[1,128,1200], name="short_input")

@mb.program(input_specs=[mb.TensorSpec(shape=(1,150,1024), dtype=ct.converters.mil.mil.types.fp16)],
            opset_version=ct.target.macOS14)
def pad_output(unpadded_output):
    return mb.pad(x=unpadded_output, pad=[0,288,0,0], mode="constant", constant_val=np.float16(0), name="padded_output")

def rename(block, aliases):
    for op in block.operations:
        for arguments in op.inputs.values():
            for value in arguments.arguments:
                if value.HasField("name"):
                    value.name = aliases.get(value.name, value.name)
        for output in op.outputs:
            output.name = aliases.get(output.name, output.name)

def splice(source, output):
    spec = ct.utils.load_spec(str(source))
    f,b = function(spec)
    slice_f, slice_b = function(convert(slice_input))
    _,pad_b = function(convert(pad_output))
    original_output = b.outputs[0]
    for template,prefix,aliases in [
        (slice_b,"input_",{"input_features":"input_features",slice_b.outputs[0]:"short_input"}),
        (pad_b,"output_",{"unpadded_output":"short_hidden",pad_b.outputs[0]:"hidden_states"}),
    ]:
        for op in template.operations:
            for out in op.outputs:
                aliases.setdefault(out.name,prefix+out.name)
        rename(template,aliases)
    rename(b,{"input_features":"short_input",original_output:"short_hidden"})
    ops = [copy.deepcopy(op) for group in (slice_b,b,pad_b) for op in group.operations]
    del b.operations[:]
    b.operations.extend(ops)
    b.outputs[0] = "hidden_states"
    next(v for v in f.inputs if v.name=="input_features").CopyFrom(slice_f.inputs[0])
    for v in spec.description.input:
        if v.name == "input_features":
            v.type.multiArrayType.shape[-1] = 3500
    spec.description.output[0].name = "hidden_states"
    spec.description.output[0].type.multiArrayType.shape[1] = 438
    weights = source/"Data/com.apple.CoreML/weights"
    ct.models.MLModel(spec,weights_dir=str(weights),skip_model_load=True).save(str(output))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("encoder", type=Path)
    parser.add_argument("--resources", type=Path, default=Path(__file__).resolve().parents[1] / "Dictate Anywhere")
    args = parser.parse_args()
    weights = args.encoder / "Data/com.apple.CoreML/weights/weight.bin"
    with weights.open("rb") as blob:
        checksum = hashlib.file_digest(blob, "sha256").hexdigest()
    if checksum != "6c7432dab450c7ada136c3b7efaceaac68cbddfba32c0cf664b07e79c8229475":
        parser.error("The encoder does not match the pinned Nano weights.")
    with tempfile.TemporaryDirectory() as working:
        intermediate = Path(working) / "short.mlpackage"
        bundled = Path(working) / "wrapped.mlpackage"
        shorten(args.encoder, intermediate, 1200)
        splice(intermediate, bundled)
        for source, resource in [
            ("Manifest.json", "manifest"),
            ("Data/com.apple.CoreML/model.mlmodel", "spec"),
            ("Data/com.apple.CoreML/weights/short-window.bin", "bin"),
        ]:
            target = args.resources / ("NanoShortEncoder." + resource)
            shutil.copyfile(bundled / source, target)


if __name__ == "__main__":
    main()
