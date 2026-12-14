#!/usr/bin/env python3
"""Verify Node patches, non-OHOS branches, and the configured ICU data build graph."""

import argparse
import ast
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--source', required=True, type=Path, help='Pristine Node 24.22.1 source')
parser.add_argument('--cxx', default='g++')
args = parser.parse_args()
root = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('ohos_build', root / 'runtime/ohos/node/build-node.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
pins = json.loads((module.HERE / 'node24-ohos-pins.json').read_text())
subprocess.run([sys.executable, str(module.HERE / 'gen-napi-rename.py'), '--source', str(args.source), '--check'],
               check=True)


def suffix(filename, target, host):
    tree = ast.parse(filename.read_text())
    function = next(node for node in tree.body if isinstance(node, ast.FunctionDef)
                    and node.name == 'configure_node')
    branch = next(node for node in ast.walk(function) if isinstance(node, ast.If)
                  and any(isinstance(statement, ast.Assign)
                          and any(isinstance(value, ast.Name) and value.id == 'shlib_suffix'
                                  for value in statement.targets) for statement in node.body))
    code = compile(ast.fix_missing_locations(ast.Module(body=[branch], type_ignores=[])), str(filename), 'exec')
    namespace = {'options': SimpleNamespace(dest_os=target), 'sys': SimpleNamespace(platform=host)}
    exec(code, namespace)
    return namespace['shlib_suffix']


def preprocess(text, flags):
    # Headers stay inert text for this branch comparison, not replaced with fake SDK declarations.
    text = '\n'.join('dsh_include ' + line if line.lstrip().startswith('#include') else line
                      for line in text.splitlines())
    result = subprocess.run([args.cxx, '-E', '-P', '-x', 'c++', '-DV8_ENABLE_WEBASSEMBLY=1', *flags, '-'], input=text,
                            capture_output=True, text=True, check=True)
    return '\n'.join(line.strip() for line in result.stdout.splitlines() if line.strip())


def configure_command():
    # Execute the recipe's argument expression so the test configures what the build uses.
    filename = module.HERE / 'build-node.py'
    tree = ast.parse(filename.read_text())
    main = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == 'main')
    assignment = next(node for node in main.body if isinstance(node, ast.Assign)
                      and any(isinstance(target, ast.Name) and target.id == 'configure' for target in node.targets))
    namespace = {'sys': sys}
    exec(compile(ast.Module(body=[assignment], type_ignores=[]), str(filename), 'exec'), namespace)
    return namespace['configure']


with tempfile.TemporaryDirectory(prefix='ohos-node-source-') as temporary:
    fixture = Path(temporary)
    shutil.copytree(args.source, fixture, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('.git', '__pycache__'))
    module.apply_patches(fixture)
    results = {'scope': 'Source and actual configure/GYP checks only; target compile and runtime NOT_RUN',
               'suffix': [], 'branches': []}
    for target, host in [('linux', 'linux'), ('android', 'linux'), ('darwin', 'darwin'), ('openharmony', 'linux')]:
        before = suffix(args.source / 'configure.py', target, host)
        after = suffix(fixture / 'configure.py', target, host)
        if target != 'openharmony':
            assert before == after
        else:
            assert before == 'so.%s' and after == 'so'
        results['suffix'].append({'target': target, 'host': host, 'before': before, 'after': after})
    for name in ['deps/uv/src/unix/linux.c', 'deps/v8/src/wasm/pgo.h', 'src/node.cc', 'src/node_main_instance.cc']:
        before, after = (args.source / name).read_text(), (fixture / name).read_text()
        for label, flags in [('linux', []), ('android', ['-D__ANDROID_API__=35']),
                             ('ohos-without-embedded-build', ['-D__OHOS__=1'])]:
            assert preprocess(before, flags) == preprocess(after, flags), (name, label)
            results['branches'].append({'file': name, 'platform': label, 'identical': True})
        flags = ['-D__OHOS__=1', '-DDSH_GO_EMBEDDED_RUNTIME=1']
        modified = preprocess(after, flags)
        assert modified != preprocess(before, flags)
        if name.endswith('linux.c'):
            start = modified.index('static int uv__use_io_uring(')
            end = modified.index('\n}', start) + 2
            assert 'return 0;' in modified[start:end] and 'getenv' not in modified[start:end]
    command = configure_command()
    environment = {**os.environ, 'PYTHONDONTWRITEBYTECODE': '1'}
    # gypd exposes the upstream graph after its conditions and variables are evaluated.
    subprocess.run([*command, '-f', 'gypd', '-DOS=openharmony'], cwd=fixture,
                   env=environment, check=True)
    config = json.loads('\n'.join(line for line in (fixture / 'config.gypi').read_text().splitlines()
                                  if not line.startswith('#')))['variables']
    icu_config = ast.literal_eval((fixture / 'icu_config.gypi').read_text())['variables']
    graph = ast.literal_eval((fixture / 'tools/icu/icu-generic.gypd').read_text())
    data_target = next(target for target in graph['targets']
                       if target['target_name'] == 'icudata' and target['toolset'] == 'target')
    data_input = (fixture / 'tools/icu' / config['icu_data_in']).resolve()
    results['icu'] = {'configure': command, 'small': config['icu_small'],
                      'major': config['icu_ver_major'], 'crossDataExtension': icu_config['icu_asm_ext'],
                      'dataBytes': data_input.stat().st_size, 'dataSha256': module.digest(data_input),
                      'actions': data_target['actions'], 'sources': data_target['sources']}
    print(json.dumps(results, indent=2))
    assert config['icu_small'] == 'false', 'OHOS needs full ICU data for Intl.Segmenter'
    assert icu_config['icu_asm_ext'] == 'c'
    actions = {action['action_name']: action for action in data_target['actions']}
    assert set(actions) == {'icupkg', 'copy', 'icudata'}, actions
    assert actions['icupkg']['inputs'] == [config['icu_data_in']]
    assert data_target['sources'] == [f'<(SHARED_INTERMEDIATE_DIR)/icudt{config["icu_ver_major"]}_dat.c']
