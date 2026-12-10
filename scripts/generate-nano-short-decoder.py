"""Generate the 150-frame Nano decoder and its six-token causal prefill graph."""
import argparse
import copy
import hashlib
from pathlib import Path
import re
import runpy


import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
import numpy as np

root = Path(__file__).resolve().parents[1]
helpers = runpy.run_path(str(Path(__file__).with_name('generate-nano-short-encoder.py')))
weight_hash = '466109cd7329c4c821a9dcd6fe100280aa07a64c7f2882a40788243d6403417f'
count = 6
cache_slots = 256

@mb.program(input_specs=[mb.TensorSpec(shape=(1, 4, count, 128), dtype=types.fp16)], opset_version=ct.target.macOS14)
def pad_cache(short_cache):
    return mb.pad(x=short_cache, pad=[0, cache_slots-count, 0, 0],
                  mode='constant', constant_val=np.float16(0), name='full_cache')

@mb.program(input_specs=[mb.TensorSpec(shape=(1, count, 1024), dtype=types.fp16)], opset_version=ct.target.macOS14)
def last_hidden(sequence):
    return mb.slice_by_index(x=sequence, begin=[0, count-1, 0], end=[1, count, 1024], name='last_hidden')


def operations_for(template, source_name, target_name):
    _, block = helpers['function'](helpers['convert'](template))
    input_name = next(iter(template.functions['main'].inputs))
    names = {input_name: source_name, block.outputs[0]: target_name}
    for op in block.operations:
        for out in op.outputs:
            names.setdefault(out.name, target_name + '_' + out.name)
    helpers['rename'](block, names)
    return list(block.operations)


def inputs(op, key=None):
    bindings = op.inputs.values() if key is None else [op.inputs[key]]
    return [arg.name for binding in bindings for arg in binding.arguments if arg.HasField('name')]


def extents(value):
    return [dimension.constant.size for dimension in value.type.tensorType.dimensions]


def token_axis(name, shape):
    if name in {'cos_cast_fp16','sin_cast_fp16','attention_mask'}:
        return 2
    if name.startswith(('var_269_cast_', 'var_277_cast_')) or len(shape) == 1:
        return 0
    if len(shape) == 4 and shape[1] in (4,8):
        return 2
    assert len(shape) in (2,3,4) and shape[0] == 1 and shape[1] == 1, (name,shape)
    return 1


def build_prefill(spec):
    spec = copy.deepcopy(spec)
    function, block = helpers['function'](spec)
    ops = [copy.deepcopy(op) for op in block.operations]
    by_result = {op.outputs[0].name: op for op in ops}
    cache_outputs = [name for name in block.outputs if re.fullmatch(r'[kv]_cache_\d_out',name)]
    assert len(cache_outputs) == 8
    token_values = {'input_id', 'position_id', 'attention_mask'}
    for feature in spec.description.input:
        if feature.name in token_values:
            shape = feature.type.multiArrayType.shape
            shape[token_axis(feature.name,shape)] = count
    for value in function.inputs:
        if value.name in token_values:
            axis = token_axis(value.name,extents(value))
            value.type.tensorType.dimensions[axis].constant.size = count

    prefix_ops = {}
    for name in cache_outputs:
        # The stock step writes one slot via a one-hot mask. Prefill starts
        # with empty caches, so all six computed rows go into slots 0...5.
        add = by_result[name]
        updated_value = inputs(add,'y')[0]
        slot_update = by_result[updated_value]
        assert inputs(slot_update,'y') == ['var_290_to_fp16']
        prefix_ops[name] = operations_for(pad_cache, inputs(slot_update,'x')[0], name)
    lm_head = by_result['linear_44_cast_fp16']
    final_hidden = inputs(lm_head,'x')[0]
    prefix_ops['linear_44_cast_fp16'] = operations_for(last_hidden, final_hidden, 'prefill_last_hidden')
    lm_head.inputs['x'].arguments[0].name = 'prefill_last_hidden'

    expanded = []
    for op in ops:
        assert len(op.outputs)==1 and not op.blocks
        name = op.outputs[0].name
        if name in prefix_ops:
            expanded.extend(prefix_ops[name])
        if name not in cache_outputs:
            expanded.append(op)

    # Remove the old one-hot update, its inputs, and any now unused constants.
    used = set(block.outputs)
    live = []
    for op in reversed(expanded):
        name = op.outputs[0].name
        if name in used:
            live.append(op)
            used.update(inputs(op))
    live.reverse()
    retained_inputs = [copy.deepcopy(value) for value in function.inputs if value.name in used]
    del function.inputs[:]
    function.inputs.extend(retained_inputs)
    retained_features = [copy.deepcopy(feature) for feature in spec.description.input if feature.name in used]
    del spec.description.input[:]
    spec.description.input.extend(retained_features)

    new_names = {op.outputs[0].name for ops in prefix_ops.values() for op in ops}
    for op in live:
        value = op.outputs[0]
        name = value.name
        if name not in new_names and token_values.intersection(inputs(op)):
            shape = extents(value)
            axis = token_axis(name,shape)
            assert shape[axis] == 1, (name,shape,axis)
            value.type.tensorType.dimensions[axis].constant.size = count
            token_values.add(name)
            if op.type == 'reshape':
                shape_const = by_result[inputs(op,'shape')[0]]
                dimensions = shape_const.attributes['val'].immediateValue.tensor.ints.values
                assert dimensions[axis] == 1, (name,dimensions)
                dimensions[axis] = count
            elif op.type == 'slice_by_index':
                mask = by_result[inputs(op,'end_mask')[0]].attributes['val'].immediateValue.tensor.bools.values
                assert mask[axis], name
            elif op.type == 'transpose':
                perm = by_result[inputs(op,'perm')[0]].attributes['val'].immediateValue.tensor.ints.values
                original = by_result[inputs(op,'x')[0]].outputs[0]
                shape = extents(original)
                assert shape[perm[axis]] == count, (name,shape,perm)
    del block.operations[:]
    block.operations.extend(live)
    return spec


def specialize_context(spec):
    """Change only the cross-attention sequence extent. Keep all 256 KV slots."""
    function, block = helpers['function'](spec)

    def specialize(type):
        for dimension in type.tensorType.dimensions:
            if dimension.constant.size == 438:
                dimension.constant.size = 150

    for value in function.inputs:
        specialize(value.type)
    for op in block.operations:
        assert not op.blocks
        for output in op.outputs:
            specialize(output.type)
        for value in op.attributes.values():
            if value.HasField('blobFileValue'):
                assert not any(d.constant.size == 438 for d in value.type.tensorType.dimensions)
            elif op.type == 'const' and value.immediateValue.tensor.HasField('ints'):
                dimensions = value.immediateValue.tensor.ints.values
                for index, dimension in enumerate(dimensions):
                    if dimension == 438:
                        dimensions[index] = 150
            specialize(value.type)
    for feature in list(spec.description.input) + list(spec.description.output):
        shape = feature.type.multiArrayType.shape
        for axis, extent in enumerate(shape):
            if extent == 438:
                shape[axis] = 150
    return spec


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('decoder', type=Path)
    parser.add_argument('--resources', type=Path, default=root/'Dictate Anywhere')
    args = parser.parse_args()
    weights = args.decoder/'Data/com.apple.CoreML/weights/weight.bin'
    with weights.open('rb') as blob:
        if hashlib.file_digest(blob, 'sha256').hexdigest() != weight_hash:
            parser.error('The decoder does not match the pinned Nano weights.')
    decoder = specialize_context(ct.utils.load_spec(str(args.decoder)))
    for name, spec in [('NanoShortDecoder', decoder), ('NanoShortPrefill', build_prefill(decoder))]:
        (args.resources/f'{name}.spec').write_bytes(spec.SerializeToString(deterministic=True))


if __name__ == '__main__':
    main()
