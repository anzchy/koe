"""Closed, read-only consumed-product graph from generated PBX and dump-package.

Only local roots inside this repository and the approved GRDB remote are known.
No Package.swift source scanning or repository-wide dependency inference.
"""
import json
import re
from pathlib import Path
from verify_package_locks import PackageLockFailure, LOCATION, VERSION, production_packages, verify_lock, _read, _pairs


def native_requires_grdb(repo, project, run, log_dir, *, swift_options=()):
    """Union over the shipped app targets; they share one project lock."""
    repo = Path(repo).resolve()
    apps = ['KoeProbe'] + (['Koe'] if 'KoeApp' in production_packages(repo) else [])
    cache, visited, active = {}, set(), set()

    def failure():
        raise PackageLockFailure('NATIVE_PACKAGE_GRAPH_UNVERIFIED')

    def local(path):
        path = Path(path)
        if path.is_symlink(): failure()
        path = path.resolve()
        if not path.is_relative_to(repo / 'apps/apple') or (path / 'Package.swift').is_symlink() or not (path / 'Package.swift').is_file(): failure()
        return path

    def metadata(path):
        path = local(path)
        if path not in cache:
            result = run(['swift', 'package', '--package-path', str(path), *swift_options, 'dump-package'], cwd=repo)
            if result.returncode: failure()
            # Raw metadata stays private; public diagnostics never echo it.
            artifact = log_dir / ('native-graph-' + str(len(cache)) + '.json')
            artifact.write_text(result.stdout); artifact.chmod(0o600)
            data = json.loads(result.stdout)
            if not isinstance(data.get('targets'), list) or not isinstance(data.get('products'), list): failure()
            deps = {}
            for entry in data.get('dependencies', []):
                if len(entry) != 1: failure()
                kind = next(iter(entry))
                if kind not in ('fileSystem', 'sourceControl') or len(entry[kind]) != 1: failure()
                dep = entry[kind][0]; identity = dep['identity'].lower()
                if identity in deps: failure()
                deps[identity] = (kind, dep)
            targets = {t['name']: t for t in data['targets']}
            products = {p['name']: p['targets'] for p in data['products']}
            if len(targets) != len(data['targets']) or len(products) != len(data['products']): failure()
            cache[path] = (targets, products, deps)
        return cache[path]

    def product(path, name):
        _, products, _ = metadata(path)
        if name not in products or not products[name]: failure()
        return any_all([target(path, t) for t in products[name]])

    def any_all(results):
        return any(results)  # list evaluation intentionally validates every edge

    def external(dep, name):
        kind, spec = dep
        if kind == 'fileSystem': return product(local(spec['path']), name)
        if (spec.get('identity') != 'grdb.swift' or name != 'GRDB'
            or spec.get('location', {}).get('remote') != [{'urlString': LOCATION}]
            or spec.get('requirement') != {'exact': [VERSION]}): failure()
        return True

    def target(path, name):
        key = (path, name)
        if key in active: failure()
        if key in visited: return visited_result[key]
        targets, _, deps = metadata(path)
        if name not in targets or targets[name].get('type') != 'regular': failure()
        active.add(key); results = []
        for edge in targets[name].get('dependencies', []):
            if len(edge) != 1: failure()
            kind, value = next(iter(edge.items()))
            if kind in ('byName', 'target'):
                if len(value) != 2 or value[1] is not None: failure()
                if value[0] not in targets: failure()
                results.append(target(path, value[0]))
            elif kind == 'product':
                if len(value) != 4 or value[2:] != [None, None] or not isinstance(value[1], str): failure()
                dep = deps.get(value[1].lower())
                if dep is None: failure()
                results.append(external(dep, value[0]))
            else: failure()
        active.remove(key); visited.add(key); visited_result[key] = any_all(results)
        return visited_result[key]

    visited_result = {}
    try:
        pbx = Path(project) / 'KoeProbe.xcodeproj/project.pbxproj'
        result = run(['plutil', '-convert', 'json', '-o', '-', str(pbx)], cwd=repo)
        if result.returncode: failure()
        data = json.loads(result.stdout)
        objects = data['objects']
        main = objects[data['rootObject']]
        if main.get('isa') != 'PBXProject': failure()
        results = []
        for app in apps:
            selected = [objects[k] for k in main['targets'] if objects[k].get('isa') == 'PBXNativeTarget' and objects[k].get('name') == app]
            if len(selected) != 1 or selected[0].get('productType') != 'com.apple.product-type.application': failure()
            references = selected[0].get('packageProductDependencies')
            if not isinstance(references, list) or not references or len(set(references)) != len(references): failure()
            for reference in references:
                item = objects[reference]
                if item.get('isa') != 'XCSwiftPackageProductDependency': failure()
                refs = [item['package']] if item.get('package') else main.get('packageReferences', [])
                candidates = []
                for ref in refs:
                    if ref not in main.get('packageReferences', []): failure()
                    package = objects[ref]
                    if package.get('isa') != 'XCLocalSwiftPackageReference': failure()
                    raw = Path(package['relativePath'])
                    path = raw if raw.is_absolute() else Path(project) / raw
                    # XcodeGen may omit package on a local product reference.
                    # Resolve that normal form only by a unique actual export among
                    # this PBXProject's attached, repository-local package roots.
                    resolved = local(path.resolve())
                    _, exports, _ = metadata(resolved)
                    if item['productName'] in exports: candidates.append(resolved)
                if len(candidates) != 1: failure()
                results.append(product(candidates[0], item['productName']))
        return any_all(results)
    except PackageLockFailure: raise
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError):
        failure()


def verify_native_lock(path, required):
    path = Path(path)
    if required:
        return verify_lock(path)
    # Even an unconsumed dependency may be resolved by some Xcode versions.
    # If present it must still be the approved real pin, never ignored.
    if path.exists() or path.is_symlink():
        data = json.loads(_read(path), object_pairs_hook=_pairs)
        if data.get('pins') == [] and data.get('version') in (2, 3):
            if 'originHash' in data and not re.fullmatch(r'[a-f0-9]{64}', data['originHash']):
                raise PackageLockFailure('PACKAGE_LOCK_INVALID')
            return True
        return verify_lock(path)
    return True
