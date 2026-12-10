#!/usr/bin/env python3
"""Verify pinned sources; publish verified downloads and extracted trees atomically."""
import argparse
import errno
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
SOURCE_FOLDERS = (
    'scintilla',
    'lexilla',
    'yaml-0.2.7',
    'tree-sitter-0.27.2',
    'tree-sitter-json-0.24.8',
    'tree-sitter-python-0.25.0',
    'tree-sitter-javascript-0.25.0',
    'tree-sitter-typescript-0.23.2',
    'tree-sitter-html-0.23.2',
    'tree-sitter-css-0.25.0',
    'tree-sitter-c-0.24.2',
    'tree-sitter-cpp-0.23.4',
    'tree-sitter-swift-0.7.4',
    'tree-sitter-rust-77a3747266f4d621d0757825e6b11edcbf991ca5',
    'tree-sitter-go-0.25.0',
    'tree-sitter-java-0.23.5',
    'tree-sitter-ruby-0.23.1',
    'tree-sitter-bash-0.25.1',
    'tree-sitter-yaml-0.7.2',
    'tree-sitter-md-0.5.4',
    'tree-sitter-sequel-0.3.13',
    'tree-sitter-xml-0.7.0',
    'tree-sitter-toml-ng-0.7.0',
    'tree-sitter-ini-f0285fe577ad298ad79f8633e643ad60646e3027',
    'tree-sitter-csv-cda48a5e890b30619da5bc3ff55be1b1d3d08c8d',
    'tree-sitter-diff-ada384ac7bfc1307f32de474620120add29998fb',
    'tree-sitter-powershell-0.26.6',
    'ts-parser-perl-2.1.2',
    'tree-sitter-lua-0.5.0',
    'tree-sitter-r-346d3707b8c9301f1051e8f6e32666e67529f7d2',
    'tree-sitter-dockerfile-0.2.0',
    'tree-sitter-make-1.1.1',
    'tree-sitter-hcl-fad991865fee927dd1de5e172fb3f08ac674d914',
    'tree-sitter-c-sharp-0.24.0',
    'tree-sitter-php-0.25.2',
    'tree-sitter-kotlin-ng-1.1.0',
    'tree-sitter-dart-0038280b774b65c1b89ba7fec50624d8baed9fe1',
    'tree-sitter-scala-0.26.14',
    'tree-sitter-objc-3.0.2',
    'tree-sitter-scss-c478c6868648eff49eb04a4df90d703dc45b312a',
    'tree-sitter-vue-ce8011a414fdf8091f4e4071752efc376f4afb08',
    'tree-sitter-svelte-ng-1.0.2',
    'tree-sitter-graphql-5e66e961eee421786bdda8495ed1db045e06b5fe',
    'tree-sitter-latex-0.6.0',
    'tree-sitter-rst-0.2.0',
    'tree-sitter-zig-1.1.2',
    'tree-sitter-elixir-0.3.5',
    'tree-sitter-haskell-0.24.1',
    'tree-sitter-ocaml-0.26.0',
    'tree-sitter-julia-e0f9dcd180fdcfcfa8d79a3531e11d99e79321d3',
    'tree-sitter-nix-0.3.0',
    'tree-sitter-clojure-3a1ace906c151dd631cf6f149b5083f2b60e6a9e',
    'tree-sitter-erlang-0.22.0',
    'tree-sitter-batch-0.11.1',
)


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def verify_tree(folder, manifest):
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError(f'Missing or linked dependency tree: {folder}')
    for relative, expected in manifest.items():
        path = folder / relative
        if path.is_symlink() or not path.is_file() or digest(path) != expected:
            raise ValueError(f'Pinned source mismatch: {folder.name}/{relative}; restore the pinned source tree.')
    for path in folder.rglob('*'):
        relative = path.relative_to(folder).as_posix()
        if path.is_symlink():
            raise ValueError(f'Unexpected vendor symlink: {folder.name}/{relative}')
        if not path.is_file() or relative in manifest:
            continue
        # These are the exact outputs of the historical in-tree Lexilla make.
        # New builds write outputs under build/vendor instead. Never allow extra source files.
        if folder.name == 'lexilla' and ((path.parent == folder / 'src' and path.suffix == '.o')
                                         or relative == 'bin/liblexilla.a'):
            continue
        if path.name == '.DS_Store':
            continue
        raise ValueError(f'Unexpected vendor file: {folder.name}/{relative}')


def obtain_archive(dependency, archive, provided=None):
    def valid(path):
        return (not path.is_symlink() and path.is_file()
                and path.stat().st_size == dependency['bytes']
                and digest(path) == dependency['sha256'])
    archive.parent.mkdir(parents=True, exist_ok=True)
    if archive.exists() or archive.is_symlink():
        if valid(archive):
            return archive
        # Refuse ambiguous links/directories; a regular corrupt cache can be reacquired next run.
        if archive.is_symlink() or not archive.is_file():
            raise ValueError(f'Unsafe dependency cache entry: {archive}')
        archive.unlink()
        raise ValueError(f'Archive checksum/size mismatch: {archive.name}; corrupt cache removed, rerun to reacquire.')
    descriptor, temporary_name = tempfile.mkstemp(prefix=archive.name + '.', suffix='.part', dir=archive.parent)
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, 'wb') as output:
            source = (provided / archive.name).open('rb') if provided else urllib.request.urlopen(dependency['url'], timeout=30)
            with source:
                size = 0
                while True:
                    block = source.read(1024 * 1024)
                    if not block:
                        break
                    size += len(block)
                    if size > dependency['bytes']:
                        raise ValueError(f'Archive exceeds pinned size: {archive.name}')
                    output.write(block)
                output.flush()
                os.fsync(output.fileno())
        if not valid(temporary):
            raise ValueError(f'Archive checksum/size mismatch: {archive.name}; partial download discarded.')
        os.replace(temporary, archive)
    finally:
        temporary.unlink(missing_ok=True)
    return archive


def extract_archive(archive, vendor, folder, manifest, *, archive_root=None):
    archive_root = folder if archive_root is None else archive_root
    for name in (folder, archive_root):
        if not re.fullmatch(r'[A-Za-z0-9._-]+', name) or name in ('.', '..'):
            raise ValueError('Expected a single dependency directory name')
    vendor.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.texttank-extract-', dir=vendor) as work:
        stage = Path(work)
        with tarfile.open(archive) as source:
            seen = set()
            for member in source.getmembers():
                path = PurePosixPath(member.name)
                if (path.is_absolute() or '..' in path.parts or not path.parts
                        or path.parts[0] != archive_root or member.name in seen
                        or not (member.isfile() or member.isdir())):
                    raise ValueError(f'Unsafe archive member: {member.name}')
                seen.add(member.name)
            # Python 3.9 supplied by Xcode has no data filter. The explicit allow-list above
            # rejects links, devices, absolute/parent paths before the equivalent safe extraction.
            if hasattr(tarfile, 'data_filter'):
                source.extractall(stage, filter='data')
            else:
                source.extractall(stage)
        verify_tree(stage / archive_root, manifest)
        target = vendor / folder
        if target.exists() or target.is_symlink():
            raise ValueError(f'Vendor destination already exists: {folder}; no tree was overwritten.')
        os.replace(stage / archive_root, target)


def scintilla_plan(root):
    """Identify the exact compiler input without acquiring or changing any files."""
    lock = json.loads((root / 'Dependencies.lock.json').read_text())
    upstream = json.loads((root / 'scripts/scintilla-source-hashes.json').read_text())
    patches = lock.get('patches', [])
    if not patches:
        return root / 'Vendor/scintilla', upstream, None
    allowed = (
        'scripts/dependency-patches/scintilla-loader-styles.patch',
        'scripts/dependency-patches/scintilla-cocoa-bidi.patch',
        'scripts/dependency-patches/scintilla-long-bidi-runs.patch',
        'scripts/dependency-patches/scintilla-display-styles.patch',
        'scripts/dependency-patches/scintilla-cocoa-tracking.patch',
        'scripts/dependency-patches/scintilla-long-line-layout.patch',
        'scripts/dependency-patches/scintilla-text-viewport.patch',
        'scripts/dependency-patches/scintilla-document-case.patch',
        'scripts/dependency-patches/scintilla-accessible-ranges.patch',
        'scripts/dependency-patches/scintilla-composition.patch',
        'scripts/dependency-patches/scintilla-accessible-frames.patch',
        'scripts/dependency-patches/scintilla-visual-carets.patch',
    )
    if tuple(item.get('path') for item in patches) != allowed[:len(patches)]:
        raise ValueError('Unsupported Scintilla patch path or order')

    expected = upstream
    layers = []
    for item in patches:
        if item.get('dependency') != 'scintilla':
            raise ValueError('Unsupported dependency patch set')
        patch = root / item['path']
        if patch.is_symlink() or not patch.is_file() or digest(patch) != item.get('sha256'):
            raise ValueError('Scintilla patch checksum mismatch')
        changes = item.get('files')
        if not isinstance(changes, dict) or not changes:
            raise ValueError('Missing pinned Scintilla patch results')
        source_path = r'src/[A-Za-z0-9_]+[.](h|cxx)'
        if item['path'] in allowed[1:]:
            source_path += r'|cocoa/[A-Za-z0-9_]+[.](h|mm)'
        if item['path'] == 'scripts/dependency-patches/scintilla-visual-carets.patch':
            source_path += r'|include/ScintillaTypes[.]h'
        for path, result in changes.items():
            if (path not in upstream or not re.fullmatch(source_path, path)
                    or not isinstance(result, str) or not re.fullmatch(r'[0-9a-f]{64}', result)
                    or expected[path] == result):
                raise ValueError(f'Invalid pinned Scintilla patch result: {path}')
        expected = {**expected, **changes}
        layers.append((patch, expected))
    dependency = next(entry for entry in lock['dependencies'] if entry['folder'] == 'scintilla')
    key = hashlib.sha256(json.dumps([dependency['sha256'], *patches], sort_keys=True).encode()).hexdigest()
    return root / 'build/scintilla-source' / key / 'scintilla', expected, layers


def prepare_scintilla(root):
    target, expected, layers = scintilla_plan(root)
    if not layers or target.exists() or target.is_symlink():
        verify_tree(target, expected)
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.prepare-', dir=target.parent) as work:
        stage = Path(work) / 'scintilla'
        shutil.copytree(root / 'Vendor/scintilla', stage, symlinks=True)
        # Run outside any enclosing checkout so Git applies vendor-relative paths.
        environment = {k: v for k, v in os.environ.items() if k not in ('GIT_DIR', 'GIT_WORK_TREE')}
        environment['GIT_CEILING_DIRECTORIES'] = str(stage.parent.resolve())
        for patch, layer_inputs in layers:
            applied = subprocess.run(['git', 'apply', '--whitespace=nowarn', str(patch)],
                                     cwd=stage, env=environment, capture_output=True, text=True)
            if applied.returncode:
                raise ValueError('Could not apply pinned Scintilla patch: ' + applied.stderr.strip())
            verify_tree(stage, layer_inputs)
        try:
            stage.rename(target)
        except OSError as error:
            if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
                raise
            verify_tree(target, expected)
    return target


def main():
    lock = json.loads((ROOT / 'Dependencies.lock.json').read_text())
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--print-scintilla-source', action='store_true')
    arguments = parser.parse_args()
    for dependency in lock['dependencies']:
        folder = dependency['folder']
        if folder not in SOURCE_FOLDERS or PurePosixPath(dependency['file']).name != dependency['file']:
            raise ValueError('Unsupported dependency folder or unsafe filename')
        manifest = json.loads((ROOT / 'scripts' / f'{folder}-source-hashes.json').read_text())
        target = ROOT / 'Vendor' / folder
        if target.exists():
            verify_tree(target, manifest)
            continue
        archive = obtain_archive(dependency, ROOT / 'build/downloads' / dependency['file'])
        extract_archive(archive, ROOT / 'Vendor', folder, manifest, archive_root=dependency.get('archiveRoot'))
    source = prepare_scintilla(ROOT)
    if arguments.print_scintilla_source:
        print(source)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, tarfile.TarError) as error:
        raise SystemExit(f'Dependency bootstrap stopped: {error}')
