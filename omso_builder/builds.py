"""Planning, running and finishing builds for both manifest forms.

Steps form: the builder runs each selected product's steps in the source
checkout, then keeps its own copy of every bundle to install
(build/omso-builder/ready/<build_id>/, APFS clones where possible) and records a
receipt (build/omso-builder/ready/<id>.json) holding a digest of each copy. The
receipt marks a ready build while those copies are unchanged, so a later build or
test run in the checkout does not take the tested build off the list. A new
receipt replaces the older ones it covers, and copies no receipt uses are removed.

Provider form: the repository's script returns jobs, the installation and its
ready builds (protocol 1, docs/MANIFEST.md). The builder runs the jobs.

Stopping: SIGTERM to the builder ends the running job and everything it started
(its process group) and raises Stopped. Installation is never interrupted.
"""
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import time

from . import installation, manifest as manifests

RECEIPTS = 'build/omso-builder/ready'
KEPT = re.compile(r'^[0-9a-f]{16}$')  # a kept copies folder: RECEIPTS/<build_id>
RUNS = 'build/omso-builder/runs'
PROTOCOL = 1
STOP_GRACE = 15  # seconds a stopped job has to exit before it is killed


class Stopped(BaseException):
    """The builder was asked to stop. Like KeyboardInterrupt, not an Exception."""


_stop = dict(requested=False)


def _on_stop(signum, frame):
    _stop['requested'] = True


def accept_stop():
    """SIGTERM asks the builder to stop. It is acted on only between jobs and while
    waiting for one, so a job is never left running unseen and installation is never
    interrupted."""
    signal.signal(signal.SIGTERM, _on_stop)


def _check_stop():
    if _stop['requested']:
        raise Stopped()


def _wait(child):
    while True:
        try:
            return child.wait(timeout=0.25)
        except subprocess.TimeoutExpired:
            _check_stop()


def _end(child):
    """Stop a job and everything it started: its process group gets SIGTERM, then SIGKILL."""
    try:
        os.killpg(child.pid, signal.SIGTERM)
        child.wait(timeout=STOP_GRACE)
    except (ProcessLookupError, PermissionError, subprocess.TimeoutExpired):
        pass
    try:
        os.killpg(child.pid, signal.SIGKILL)  # anything still left in the group
    except (ProcessLookupError, PermissionError):
        pass
    child.wait()


class ProviderError(RuntimeError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def provider_call(manifest, manifest_root, request, timeout=300):
    """One JSON request to the repository's provider script."""
    command = [manifests.expand(item, dict(manifest=manifest_root)) for item in manifest['provider']['run']]
    try:
        result = subprocess.run(command, cwd=manifest_root, input=json.dumps(dict(protocol=PROTOCOL, **request)),
                                text=True, capture_output=True, env=installation.environment(), timeout=timeout)
    except (OSError, subprocess.SubprocessError) as error:
        raise ProviderError('provider_failed', f'The repository build script could not run ({error}).')
    try:
        response = json.loads(result.stdout)
    except ValueError:
        response = None
    if not isinstance(response, dict):
        detail = result.stderr.strip()[-600:]
        raise ProviderError('provider_failed', 'The repository build script returned no result.' +
                            (' ' + detail if detail else ''))
    if result.returncode or response.get('ok') is not True:
        error = response.get('error') if isinstance(response.get('error'), dict) else {}
        raise ProviderError(str(error.get('code') or 'provider_failed'),
                            str(error.get('message') or 'The repository build script reported a failure.'))
    return response


def _jobs(jobs, roots):
    if not isinstance(jobs, list) or not jobs:
        raise ProviderError('provider_failed', 'The repository build script planned no jobs.')
    checked = []
    for job in jobs:
        if (not isinstance(job, dict) or set(job) - {'name', 'run', 'cwd', 'env'} or
                not isinstance(job.get('name'), str) or not isinstance(job.get('run'), list) or not job['run'] or
                any(not isinstance(item, str) for item in job['run']) or not isinstance(job.get('cwd'), str) or
                not any(Path(job['cwd']).resolve() == root for root in roots) or
                not isinstance(job.get('env', {}), dict) or
                any(not isinstance(key, str) or not isinstance(value, str) for key, value in job.get('env', {}).items())):
            raise ProviderError('provider_failed', 'The repository build script planned an invalid job.')
        checked.append(dict(name=job['name'], run=job['run'], cwd=job['cwd'], env=job.get('env', {})))
    return checked


def plan(source, manifest, products, options, preview):
    """{form, jobs, run_dir}. Products run in manifest order."""
    root = Path(source['path'])
    manifest_root = source['manifest']['path']
    if 'provider' in manifest:
        response = provider_call(manifest, manifest_root, dict(
            operation='plan', source_dir=str(root), products=products, options=options, preview=preview))
        roots = {root.resolve(), Path(manifest_root).resolve()}
        return dict(form='provider', jobs=_jobs(response.get('jobs'), roots), run_dir=None)
    run_dir = root / RUNS / (time.strftime('%Y%m%d-%H%M%S') + '-' + secrets.token_hex(3))
    values = dict(source=str(root), manifest=manifest_root, jobs=str(os.cpu_count() or 4),
                  run=str(run_dir), tmp=str(run_dir / 'tmp'))
    jobs = []
    for product in manifest['products']:
        if product['name'] not in products:
            continue
        for step in product['steps']:
            jobs.append(dict(name=product['name'] + ': ' + step['name'],
                             run=[manifests.expand(item, values) for item in step['run']],
                             cwd=str(root / step['cwd']) if 'cwd' in step else str(root),
                             env={key: manifests.expand(value, values) for key, value in step.get('env', {}).items()}))
    return dict(form='steps', jobs=jobs, run_dir=str(run_dir))


def execute(planned, preview, log):
    """Run the jobs in order and stop at the first failure. Returns the exit code."""
    if preview and planned['form'] == 'steps':
        for job in planned['jobs']:
            print(f'== {job["name"]}\n+ {shlex.join(job["run"])}', file=log)
        print('Preview only: nothing was built or installed.', file=log, flush=True)
        return 0
    if planned['run_dir']:
        Path(planned['run_dir'], 'tmp').mkdir(parents=True)
    try:
        for job in planned['jobs']:
            _check_stop()
            print(f'\n== {job["name"]}\n+ {shlex.join(job["run"])}', file=log, flush=True)
            started = time.monotonic()
            try:
                # Its own process group, so a stop reaches everything the job starts.
                child = subprocess.Popen(job['run'], cwd=job['cwd'], env=installation.environment(job['env']),
                                         stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
            except OSError as error:
                print(f'Could not start {job["run"][0]}: {error}', file=log, flush=True)
                code = 127
            else:
                try:
                    code = _wait(child)
                except BaseException:
                    print(f'\nStopping {job["name"]}…', file=log, flush=True)
                    _end(child)
                    print(f'Stopped after {round(time.monotonic() - started)} seconds.', file=log, flush=True)
                    raise
            print(f'Step elapsed: {round(time.monotonic() - started)} seconds (exit {code}).', file=log, flush=True)
            if code:
                return code if code > 0 else 128 - code
    except BaseException:
        # A stopped run's own folder is of no use; the checkout's build outputs stay.
        if planned['run_dir']:
            shutil.rmtree(planned['run_dir'], ignore_errors=True)
        raise
    return 0


def _copies(manifest, root, products):
    return [dict(product=product['name'], copy=str(root / item['copy']), to=item['to'])
            for product in manifest['products'] if product['name'] in products for item in product['install']]


def _receipt_id(products):
    return '+'.join(sorted(products)).replace('/', '_')


def _actions(copies):
    return dict(actions=[dict(copy=item['copy'], to=item['to']) for item in copies])


def _keep(copies, folder):
    """Copy each built bundle into folder and return the copies to install, with digests.

    A bundle listed by several products is kept once. ditto keeps symlinks, modes and
    extended attributes (code signatures) as the installation does, and clones files
    on APFS, so a copy takes no space until the checkout's bundle is rebuilt.
    """
    folder.mkdir(parents=True)
    kept, by_bundle = [], {}
    for item in copies:
        if item['copy'] not in by_bundle:
            bundle = Path(item['copy'])
            target = folder / bundle.name
            if target.exists():
                raise installation.InstallationError(f'Two different bundles are named {bundle.name}.')
            before = installation.tree_digest(bundle)
            result = subprocess.run(['/usr/bin/ditto', '--clone', str(bundle), str(target)],
                                    stdin=subprocess.DEVNULL, capture_output=True, text=True)
            if result.returncode:
                raise installation.InstallationError(
                    f'Could not keep a copy of {bundle.name}: {result.stderr.strip()[-300:]}')
            digest = installation.tree_digest(target)
            if digest != before:
                raise installation.InstallationError(f'{bundle.name} changed while it was kept. Build again.')
            by_bundle[item['copy']] = dict(copy=str(target), digest=digest)
        kept.append(dict(item, **{'from': item['copy']}, **by_bundle[item['copy']]))
    return kept


def _prune(folder, receipt):
    """Remove the receipts the new one covers (all their products were rebuilt) and
    every kept copies folder that no remaining receipt uses (including leftovers of
    an interrupted build)."""
    used = {receipt['build_id']}
    for file in folder.glob('*.json'):
        if file.name.startswith('.') or file.stem == receipt['id']:
            continue
        try:
            other = json.loads(file.read_text())
            covered = set(other['products']) <= set(receipt['products'])
            build_id = other['build_id']
        except (OSError, ValueError, KeyError, TypeError):
            continue  # never listed as ready; its copies, if any, go below
        if covered:
            file.unlink()
        else:
            used.add(build_id)
    for entry in folder.iterdir():
        if KEPT.match(entry.name) and entry.name not in used and entry.is_dir() and not entry.is_symlink():
            shutil.rmtree(entry, ignore_errors=True)


def finish(source, manifest, planned, products, options):
    """After a successful run: the prepared installation (and, for steps, its kept copies and receipt)."""
    root = Path(source['path'])
    if planned['form'] == 'provider':
        response = provider_call(manifest, source['manifest']['path'], dict(
            operation='installation', source_dir=str(root), products=products, options=options))
        return installation.prepare(response.get('installation'), source, manifest['lock'])
    copies = _copies(manifest, root, products)
    # The installation policy checks the built bundles themselves before they are kept.
    installation.prepare(_actions(copies), source, manifest['lock'])
    folder = root / RECEIPTS
    build_id = secrets.token_hex(8)
    try:
        kept = _keep(copies, folder / build_id)
        prepared = installation.prepare(_actions(kept), source, manifest['lock'])
        receipt = dict(schema=1, id=_receipt_id(products), build_id=build_id, products=products,
                       configuration=next((product.get('configuration', '') for product in manifest['products']
                                           if product['name'] in products), ''),
                       built=int(time.time()), head=source['head'], branch=source['branch'], dirty=source['dirty'],
                       copies=kept)
        temporary = folder / ('.' + receipt['id'] + '.json')
        temporary.write_text(json.dumps(receipt, indent=2) + '\n')
        os.replace(temporary, folder / (receipt['id'] + '.json'))
    except BaseException:
        shutil.rmtree(folder / build_id, ignore_errors=True)
        raise
    try:
        _prune(folder, receipt)
    except OSError:
        pass  # tidying up older copies never fails a tested build
    return prepared


def _installed_copy(item, staging_root):
    folder = Path(staging_root) / item['to'].lstrip('/') if staging_root else Path(item['to'])
    return folder / Path(item['copy']).name


def _receipt(root, build_id_key):
    """A steps receipt whose bundles are unchanged, or None."""
    if not build_id_key or '/' in build_id_key or build_id_key.startswith('.'):
        return None
    file = Path(root) / RECEIPTS / (build_id_key + '.json')
    try:
        receipt = json.loads(file.read_text())
        if receipt.get('schema') != 1 or receipt['id'] != build_id_key or not receipt['copies']:
            return None
        for item in receipt['copies']:
            if not str(Path(item['copy']).resolve()).startswith(str(Path(root).resolve()) + '/'):
                return None
            if installation.tree_digest(item['copy']) != item['digest']:
                return None
        return receipt
    except (OSError, ValueError, KeyError, TypeError):
        return None


def _steps_ready(source, staging_root):
    builds = []
    for file in sorted((Path(source['path']) / RECEIPTS).glob('*.json')):
        receipt = _receipt(source['path'], file.stem)
        if receipt is None:
            continue
        installed = []
        for product in receipt['products']:
            copies = [item for item in receipt['copies'] if item['product'] == product]
            try:
                if all(installation.tree_digest(_installed_copy(item, staging_root)) == item['digest'] for item in copies):
                    installed.append(product)
            except (OSError, ValueError):
                pass
        builds.append(dict(id=receipt['id'], build_id=receipt['build_id'], products=receipt['products'],
                           configuration=receipt['configuration'], version='', revision=receipt['head'],
                           dirty=receipt['dirty'], created=receipt['built'], installed=installed,
                           installer_running=False))
    return builds


READY_FIELDS = {'source_dir', 'id', 'build_id', 'products', 'configuration', 'version', 'revision', 'dirty',
                'created', 'installed', 'installer_running'}


def ready(manifest, manifest_root, members, staging_root=None):
    """[(source, build)] for the given sources that share one manifest."""
    if 'provider' not in manifest:
        return [(source, build) for source in members for build in _steps_ready(source, staging_root)]
    response = provider_call(manifest, manifest_root, dict(operation='ready',
                                                           source_dirs=[source['path'] for source in members]))
    by_path = {source['path']: source for source in members}
    result = []
    for build in response.get('builds') or []:
        if (not isinstance(build, dict) or set(build) != READY_FIELDS or build['source_dir'] not in by_path or
                not isinstance(build['id'], str) or not isinstance(build['build_id'], str) or
                not isinstance(build['products'], list) or not isinstance(build['installed'], list)):
            raise ProviderError('provider_failed', 'The repository build script listed an invalid ready build.')
        result.append((by_path[build['source_dir']], {key: value for key, value in build.items() if key != 'source_dir'}))
    return result


def ready_installation(source, manifest, build, build_id):
    """The prepared installation of one ready build, without rebuilding it."""
    if 'provider' in manifest:
        response = provider_call(manifest, source['manifest']['path'], dict(
            operation='ready_installation', source_dir=source['path'], id=build, build_id=build_id))
        return installation.prepare(response.get('installation'), source, manifest['lock'])
    receipt = _receipt(source['path'], build)
    if receipt is None or receipt['build_id'] != build_id:
        raise ProviderError('build_not_ready', 'That build is no longer ready. Refresh the list.')
    return installation.prepare(_actions(receipt['copies']), source, manifest['lock'])
