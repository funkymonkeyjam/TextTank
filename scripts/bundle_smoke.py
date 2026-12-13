#!/usr/bin/env python3
"""Inspect the built bundle and open a disposable UTF-8 file through its real entry point."""
import json
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]


def verify_resources(app):
    source = ROOT / 'Resources'
    resources = app / 'Contents/Resources'
    info = app / 'Contents/Info.plist'
    subprocess.run(['plutil', '-lint', str(info)], check=True, stdout=subprocess.DEVNULL)
    with info.open('rb') as handle:
        product = plistlib.load(handle)
    with (source / 'Info.plist').open('rb') as handle:
        declared = plistlib.load(handle)
    expected = {'CFBundleIdentifier': 'app.texttank.editor', 'CFBundleExecutable': 'TextTank',
                'LSMinimumSystemVersion': os.environ['DEPLOYMENT_TARGET']}
    for key in ['CFBundleVersion', 'CFBundleShortVersionString', 'CFBundleDocumentTypes']:
        expected[key] = declared[key]
    for key, value in expected.items():
        if product.get(key) != value:
            raise ValueError(f'Incorrect bundle {key}: {product.get(key)!r}')
    actions = json.loads((resources / 'Metadata.appintents/extract.actionsdata').read_bytes())['actions']
    draft = actions['CreateTextTankDraftIntent']
    if (not draft['isDiscoverable'] or not draft['openAppWhenRun']
            or [(p['name'], p['isOptional']) for p in draft['parameters']]
            != [('text', False), ('suggestedName', True)]):
        raise ValueError('The bundled Create Draft action has an unexpected Shortcuts interface.')
    saved = actions['RunTextTankSavedSearchIntent']
    if (not saved['isDiscoverable'] or not saved['openAppWhenRun']
            or [p['name'] for p in saved['parameters']] != ['search', 'returnCount']):
        raise ValueError('The bundled saved search action has an unexpected Shortcuts interface.')
    # Verify Spotlight eligibility in the extracted metadata, separately from live indexing.
    for key, required, extra in [('CreateTextTankDraftIntent', 'text', ['suggestedName']),
                                 ('CompareTextTankFilesIntent', 'files', [])]:
        action = actions[key]
        summary = action['actionConfiguration']['actionSummary']['wrapper']
        if (not action['isDiscoverable'] or not action['openAppWhenRun']
                or action['visibilityMetadata']['assistantOnly']
                or summary['summaryString']['parameterIdentifiers'] != [required]
                or summary['otherParameterIdentifiers'] != extra):
            raise ValueError(f'Unexpected Mac action summary for {key}')
    if (saved['parameters'][0]['valueType']['entity']['wrapper']['typeName'] != 'SavedTextTankSearch'
            or saved['parameters'][1]['typeSpecificMetadata'] != [
                'LNValueTypeSpecificMetadataKeyDefaultValue', {'int': {'wrapper': 0}}]
            or saved['outputType'] != actions['OpenTextTankLocationIntent']['parameters'][1]['valueType']):
        raise ValueError('Saved Search needs a search identity and a default-off match count.')
    open_file = actions['OpenTextTankFileIntent']
    location = actions['OpenTextTankLocationIntent']
    parameters = location['parameters']
    if (not location['isDiscoverable'] or not location['openAppWhenRun']
            or [value['name'] for value in parameters] != ['file', 'line', 'column']
            or parameters[0]['valueType'] != open_file['parameters'][0]['valueType']
            or parameters[1]['valueType'] != parameters[2]['valueType']):
        raise ValueError('The bundled Open at Location action has an unexpected Shortcuts interface.')
    # Brand SVGs/ICON.md are design sources. The two font licenses ship with the app.
    for path in sorted(source.rglob('*')):
        if not path.is_file() or path.name.startswith('.') or path == source / 'Info.plist':
            continue
        if path.parent == source / 'Brand' and (path.suffix == '.svg' or path.name == 'ICON.md'):
            continue
        if path.suffix == '.xcstrings':
            catalog = json.loads(path.read_bytes())
            locales = {catalog['sourceLanguage']}
            for entry in catalog['strings'].values():
                locales.update(entry.get('localizations', {}))
            for locale in locales:
                translated = [entry['localizations'][locale] for entry in catalog['strings'].values()
                              if locale in entry.get('localizations', {})]
                extensions = {'.stringsdict' if 'variations' in entry or 'substitutions' in entry else '.strings'
                              for entry in translated}
                for extension in sorted(extensions):
                    compiled = resources / (locale + '.lproj') / (path.stem + extension)
                    subprocess.run(['plutil', '-lint', str(compiled)], check=True, stdout=subprocess.DEVNULL)
        elif (resources / path.name).read_bytes() != path.read_bytes():
            raise ValueError(f'Incorrect bundled resource {path.name}')
    return app / 'Contents/MacOS' / product['CFBundleExecutable']


def launch(executable):
    with tempfile.TemporaryDirectory(prefix='texttank-bundle-') as temporary:
        root = pathlib.Path(temporary).resolve()
        file = root / 'owned smoke document.txt'
        expected = 'Bundled editor\n雪\n'.encode()
        file.write_bytes(expected)
        env = dict(os.environ, TMPDIR=str(root), CFFIXED_USER_HOME=str(root),
                   TEXTTANK_SUPPORT_DIRECTORY=str(root / 'support'))
        result = subprocess.run([executable, '--smoke-test', file], env=env, capture_output=True, timeout=20)
        if result.returncode:
            raise ValueError(f'Bundle launch failed ({result.returncode}): {result.stderr.decode(errors="replace")}')
        lines = result.stdout.splitlines()
        if len(lines) != 1:
            raise ValueError('Expected one JSON status line from the application')
        status = json.loads(lines[0])
        if (pathlib.Path(status['file']).resolve() != file or status['editorBytes'] != len(expected)
                or status['windowCreated'] is not True or file.read_bytes() != expected):
            raise ValueError(f'Bundled application did not present the owned document: {status!r}')


def main():
    app = pathlib.Path(sys.argv[1]).resolve()
    executable = verify_resources(app)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', app], check=True)
    bridge = app / 'Contents/Frameworks/EditorBridge.framework/Versions/A/EditorBridge'
    linkage = subprocess.check_output(['otool', '-L', bridge], text=True)
    if '@rpath/Scintilla.framework/' not in linkage:
        raise ValueError('EditorBridge lacks its bundled Scintilla dependency')
    launch(executable)
    print('PASS BundleSmoke: signed bundled resources and file-backed editor window')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f'Bundle smoke failed: {error}')
