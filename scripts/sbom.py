#!/usr/bin/env python3
"""Writes an SPDX 2.3 SBOM for a finished CEF build, and its CycloneDX 1.6 form.

Chromium's own tools/licenses/licenses.py finds the third-party directories the
shipped GN target depends on and parses their README.chromium metadata, the
same discovery as its `license_file --gn-target` command. Its SPDX writer
records only names and license texts, so this script writes the document
itself and adds each dependency's version, URL, declared license, CPE and
package URL.

Usage: sbom.py --src <chromium/src> --out-dir <out/Release_GN_x64>
           --gn-target //cef:libcef --target linux-x64 --pins pins.json
           --revision <commit> --repository <owner/name> --created <time>
           --output <file>
       sbom.py finish --input <candidate SBOM> --output <file>
           --package-file <name.tar.gz> --sha256 <package checksum>
       sbom.py cyclonedx --input <finished SBOM> --output <file>
       sbom.py validate <file>...

`finish` turns a candidate's SBOM into the published one: it records the
package file and its checksum, and applies the same identifier, license and
supplier rules as a new build, so candidates built before a rule changed are
published with it. `cyclonedx` writes a finished SBOM as a CycloneDX 1.6
document with the same content. `validate` checks SPDX documents with the SPDX
project's spdx-tools, and CycloneDX documents (*.cdx.json) against the
CycloneDX schema with cyclonedx-python-lib.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import uuid
from urllib.parse import quote, unquote

# README.chromium fields that licenses.py does not parse by default.
EXTRA_FIELDS = ['Version', 'Revision', 'CPEPrefix']
# Placeholders README.chromium files use instead of a version or revision.
# "DEPS" means the revision Chromium's DEPS file pins.
UNKNOWN_VALUES = {'', 'n/a', 'na', 'none', 'unknown', 'latest', 'main', 'master', 'head', 'trunk', 'see below',
                  'deps', 'git', 'tot'}
# Deprecated SPDX license identifiers, which validators reject or misread, and
# the expressions that replace them on the SPDX license list.
DEPRECATED_LICENSES = {
    'agpl-1.0': 'AGPL-1.0-only',
    'agpl-3.0': 'AGPL-3.0-only',
    'bzip2-1.0.5': 'bzip2-1.0.6',
    'ecos-2.0': 'GPL-2.0-or-later WITH eCos-exception-2.0',
    'gfdl-1.1': 'GFDL-1.1-only',
    'gfdl-1.2': 'GFDL-1.2-only',
    'gfdl-1.3': 'GFDL-1.3-only',
    'gpl-1.0': 'GPL-1.0-only',
    'gpl-1.0+': 'GPL-1.0-or-later',
    'gpl-2.0': 'GPL-2.0-only',
    'gpl-2.0+': 'GPL-2.0-or-later',
    'gpl-2.0-with-autoconf-exception': 'GPL-2.0-only WITH Autoconf-exception-2.0',
    'gpl-2.0-with-bison-exception': 'GPL-2.0-or-later WITH Bison-exception-2.2',
    'gpl-2.0-with-classpath-exception': 'GPL-2.0-only WITH Classpath-exception-2.0',
    'gpl-2.0-with-font-exception': 'GPL-2.0-only WITH Font-exception-2.0',
    'gpl-2.0-with-gcc-exception': 'GPL-2.0-only WITH GCC-exception-2.0',
    'gpl-3.0': 'GPL-3.0-only',
    'gpl-3.0+': 'GPL-3.0-or-later',
    'gpl-3.0-with-autoconf-exception': 'GPL-3.0-only WITH Autoconf-exception-3.0',
    'gpl-3.0-with-gcc-exception': 'GPL-3.0-only WITH GCC-exception-3.1',
    'lgpl-2.0': 'LGPL-2.0-only',
    'lgpl-2.0+': 'LGPL-2.0-or-later',
    'lgpl-2.1': 'LGPL-2.1-only',
    'lgpl-2.1+': 'LGPL-2.1-or-later',
    'lgpl-3.0': 'LGPL-3.0-only',
    'lgpl-3.0+': 'LGPL-3.0-or-later',
    'standardml-nj': 'SMLNJ',
    'wxwindows': 'GPL-2.0-or-later WITH WxWindows-exception-3.1',
}
CEF_SUPPLIER = 'Organization: Chromium Embedded Framework Authors'
CHROMIUM_SUPPLIER = 'Organization: The Chromium Authors'


def spdx_id(value):
    return re.sub(r'[^A-Za-z0-9.-]', '-', value)


def known(value):
    value = (value or '').strip()
    if value.lower() in UNKNOWN_VALUES or re.match(r'(?i)git\b', value):
        return None
    return value


def download_location(url):
    for token in re.split(r'[\s,]+', url or ''):
        if re.fullmatch(r'https?://[^\s"<>]+', token):
            return token
    return 'NOASSERTION'


def cpe23_value(value):
    """Escapes one CPE 2.3 formatted-string component."""
    return re.sub(r'([^A-Za-z0-9._-])', r'\\\1', value)


def cpe_ref(prefix, version):
    """Returns a CPE 2.3 SPDX external reference for a README.chromium
    CPEPrefix (CPE 2.3 or 2.2 form), completing it with the version when the
    prefix has none. Scanners match CPE 2.3, so 2.2 prefixes are converted.
    A CPE without a version would match every vulnerability of the product,
    so there is none without one."""
    prefix = (prefix or '').strip()
    version = version if version and re.fullmatch(r'[A-Za-z0-9._+~-]+', version) else None
    if prefix.startswith('cpe:2.3:'):
        parts = re.split(r'(?<!\\):', prefix[len('cpe:2.3:'):])
    elif prefix.startswith('cpe:/'):
        parts = [cpe23_value(unquote(part)) for part in prefix[len('cpe:/'):].split(':')]
    else:
        return None
    if len(parts) < 3 or not all(parts[:3]) or len(parts) > 11:
        return None
    if len(parts) == 3 and version:
        parts.append(cpe23_value(version))
    if len(parts) < 4 or not known(parts[3]) or parts[3] in ('*', '-'):
        return None
    parts = [part or '*' for part in parts] + ['*'] * (11 - len(parts))
    return {'referenceCategory': 'SECURITY', 'referenceType': 'cpe23Type',
            'referenceLocator': 'cpe:2.3:' + ':'.join(parts)}


def cpe22_to_23(locator):
    reference = cpe_ref(locator, None)
    return reference['referenceLocator'] if reference else None


def purl(location, name, version, revision, directory):
    """Returns a package URL for a third-party package: pkg:cargo for vendored
    crates, pkg:github for GitHub repositories, and pkg:generic with the
    repository as vcs_url for other git repositories at a known revision."""
    if re.fullmatch(r'(?:.*/)?third_party/rust/[^/]+/v[^/]+', directory or '') and version:
        return f'pkg:cargo/{name}@{quote(version, safe="")}'
    github = re.match(r'https?://(?:www\.)?github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)', location)
    ref = revision or version
    if github and ref:
        owner, repository = github.group(1).lower(), re.sub(r'\.git$', '', github.group(2)).lower()
        return f'pkg:github/{owner}/{repository}@{quote(ref, safe="")}'
    git = re.fullmatch(r'(https?://[^\s?#]+?)/?', location)
    if git and revision and ('googlesource.com/' in location or location.endswith('.git')):
        url = git.group(1)
        base = re.sub(r'\.git$', '', url.rsplit('/', 1)[-1]).lower()
        if re.fullmatch(r'[a-z0-9._-]+', base):
            return f"pkg:generic/{base}@{revision}?vcs_url={quote(f'git+{url}@{revision}', safe='')}"
    return None


def spdx_ids():
    """The SPDX license and exception identifiers in scripts/spdx-ids.txt, by
    their lowercase form."""
    if not hasattr(spdx_ids, 'cache'):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'spdx-ids.txt')
        with open(path, encoding='utf-8') as f:
            spdx_ids.cache = {line.lower(): line for line in f.read().splitlines()
                              if line and not line.startswith('#')}
    return spdx_ids.cache


def canonical_term(term):
    """A license term ("X" or "X WITH Y") with each listed identifier in its
    SPDX case: README.chromium files write some in lowercase ("mit"), which
    SPDX accepts but CycloneDX does not."""
    return ' WITH '.join(spdx_ids().get(word.lower(), word) for word in term.split(' WITH '))


def normalize_license(expression):
    """Replaces deprecated SPDX identifiers in an AND list of licenses and
    writes the others in their SPDX case."""
    if not expression or expression == 'NOASSERTION':
        return expression
    terms = [canonical_term(DEPRECATED_LICENSES.get(term.lower(), term)) for term in expression.split(' AND ')]
    return ' AND '.join(dict.fromkeys(terms))


def repository_owner(document):
    match = re.match(r'https://github\.com/([^/]+)/', document.get('documentNamespace', ''))
    return match.group(1) if match else None


def finish(document):
    """Applies the identifier, license and supplier rules to a document in
    place. Running it again changes nothing, so it can finish candidates whose
    SBOM an older sbom.py wrote."""
    owner = repository_owner(document)
    creators = document['creationInfo']['creators']
    if owner and f'Organization: {owner}' not in creators:
        creators.insert(0, f'Organization: {owner}')
    root = document['documentDescribes'][0]
    suppliers = {'SPDXRef-Package-cef': CEF_SUPPLIER, 'SPDXRef-Package-chromium': CHROMIUM_SUPPLIER}
    if owner:
        suppliers[root] = suppliers['SPDXRef-Package-cef-distro-patches'] = f'Organization: {owner}'
    for package in document['packages']:
        if package['SPDXID'] in suppliers:
            package.setdefault('supplier', suppliers[package['SPDXID']])
        package['licenseDeclared'] = normalize_license(package.get('licenseDeclared'))
        comment = package.get('comment', '')
        directory = re.match(r'From (\S+)', comment)
        if not directory:
            continue
        revision = re.search(r' at revision ([0-9a-f]{7,40})\b', comment)
        revision = revision.group(1) if revision else None
        version = package.get('versionInfo')
        if version and not known(version):
            del package['versionInfo']
            version = None
        if version and re.fullmatch(r'[0-9a-f]{40}', version):
            revision, version = version, None
        if revision and 'versionInfo' not in package:
            package['versionInfo'] = revision
        refs = []
        for ref in package.get('externalRefs', []):
            if ref['referenceType'] in ('cpe22Type', 'cpe23Type'):
                # Converts 2.2 and drops a CPE whose version is a placeholder.
                converted = cpe22_to_23(ref['referenceLocator'])
                if not converted:
                    continue
                ref = dict(ref, referenceType='cpe23Type', referenceLocator=converted)
            refs.append(ref)
        if not any(ref['referenceType'] == 'purl' for ref in refs):
            locator = purl(package.get('downloadLocation', ''), package['name'], version, revision, directory.group(1))
            if locator:
                refs.append({'referenceCategory': 'PACKAGE-MANAGER', 'referenceType': 'purl',
                             'referenceLocator': locator})
        if refs:
            package['externalRefs'] = refs
        else:
            package.pop('externalRefs', None)
    return document


class Document:
    def __init__(self, name, namespace, created, creators):
        self.packages = []
        self.relationships = []
        self.licenses = {}
        self.ids = set()
        self.content = {
            'spdxVersion': 'SPDX-2.3',
            'dataLicense': 'CC0-1.0',
            'SPDXID': 'SPDXRef-DOCUMENT',
            'name': name,
            'documentNamespace': namespace,
            'creationInfo': {'created': created, 'creators': creators},
        }

    def unique_id(self, base):
        candidate, number = base, 1
        while candidate.lower() in self.ids:
            number += 1
            candidate = f'{base}-{number}'
        self.ids.add(candidate.lower())
        return candidate

    def license_expression(self, value, package, license_text, is_spdx):
        """Chromium's License field lists every license that applies,
        separated by commas. Identifiers outside the SPDX list become a
        LicenseRef carrying the package's license file text."""
        terms = []
        for token in (t.strip() for t in (value or '').split(',')):
            if not token:
                continue
            if token.lower() in DEPRECATED_LICENSES:
                terms.append(DEPRECATED_LICENSES[token.lower()])
                continue
            if not token.startswith('LicenseRef-') and re.fullmatch(r'[A-Za-z0-9.+-]+', token) and is_spdx(token):
                terms.append(token)
                continue
            text = license_text()
            key = (token, text)
            if key not in self.licenses:
                ref = self.unique_id(spdx_id(f'LicenseRef-{package}-{token.removeprefix("LicenseRef-")}'))
                self.licenses[key] = {'licenseId': ref, 'name': token, 'extractedText': text or 'NOASSERTION'}
            terms.append(self.licenses[key]['licenseId'])
        if not terms:
            return 'NOASSERTION'
        unique = list(dict.fromkeys(terms))
        return ' AND '.join(unique) if len(unique) > 1 else unique[0]

    def add_package(self, base_id, name, *, version=None, location='NOASSERTION', homepage=None,
                    license_declared='NOASSERTION', refs=(), comment=None, purpose=None):
        package = {
            'SPDXID': self.unique_id(spdx_id(base_id)),
            'name': name,
        }
        if version:
            package['versionInfo'] = version
        package['downloadLocation'] = location
        if homepage:
            package['homepage'] = homepage
        package.update({
            'filesAnalyzed': False,
            'licenseConcluded': 'NOASSERTION',
            'licenseDeclared': license_declared,
            'copyrightText': 'NOASSERTION',
        })
        if purpose:
            package['primaryPackagePurpose'] = purpose
        if comment:
            package['comment'] = comment
        refs = [r for r in refs if r]
        if refs:
            package['externalRefs'] = refs
        self.packages.append(package)
        return package['SPDXID']

    def relate(self, element, kind, related):
        self.relationships.append({'spdxElementId': element, 'relationshipType': kind, 'relatedSpdxElement': related})

    def to_dict(self):
        content = dict(self.content)
        content['documentDescribes'] = [self.packages[0]['SPDXID']]
        content['packages'] = self.packages
        content['relationships'] = [
            {'spdxElementId': 'SPDXRef-DOCUMENT', 'relationshipType': 'DESCRIBES',
             'relatedSpdxElement': self.packages[0]['SPDXID']}
        ] + self.relationships
        if self.licenses:
            content['hasExtractedLicensingInfos'] = list(self.licenses.values())
        return content


def to_json(document):
    return json.dumps(document, indent=2, ensure_ascii=False) + '\n'


def build_document(dependencies, pins, target, revision, repository, created, is_spdx):
    """dependencies: README.chromium metadata dicts as licenses.py returns
    them, each with 'dir' and absolute 'License File' paths."""
    upstream = pins['cef_version'].split('+')[0]
    name = f'cef-{upstream}-{target}'
    repository_url = f'https://github.com/{repository}'
    document = Document(
        name,
        f'{repository_url}/spdx/{name}-{revision}',
        created,
        ['Tool: cef-distro scripts/sbom.py', 'Tool: chromium tools/licenses/licenses.py'],
    )
    distribution = document.add_package(
        f'SPDXRef-Package-{name}', name, version=pins['cef_version'],
        license_declared='BSD-3-Clause', purpose='LIBRARY',
        comment=(f"CEF {pins['cef_version']} for {target}, built from the pinned CEF and Chromium sources "
                 f'with the patches of {repository_url} at {revision}. Third-party packages are those '
                 "the shipped GN target depends on, as Chromium's tools/licenses/licenses.py finds them; "
                 'some are only used to build it.'))
    cef = document.add_package(
        'SPDXRef-Package-cef', 'Chromium Embedded Framework', version=pins['cef_version'],
        location=f"git+https://bitbucket.org/chromiumembedded/cef.git@{pins['cef_commit']}",
        homepage='https://bitbucket.org/chromiumembedded/cef', license_declared='BSD-3-Clause')
    chromium = document.add_package(
        'SPDXRef-Package-chromium', 'Chromium', version=pins['chromium_tag'],
        location=f"git+https://chromium.googlesource.com/chromium/src.git@{pins['chromium_commit']}",
        homepage='https://www.chromium.org', license_declared='BSD-3-Clause',
        refs=[cpe_ref('cpe:2.3:a:google:chrome', pins['chromium_tag'])])
    patches = document.add_package(
        'SPDXRef-Package-cef-distro-patches', 'cef-distro patches', version=revision,
        location=f'git+{repository_url}.git@{revision}', homepage=repository_url,
        comment='Patches applied to CEF and Chromium before the build.')
    for element in (cef, chromium):
        document.relate(distribution, 'CONTAINS', element)
        document.relate(patches, 'PATCH_APPLIED', element)

    for metadata in sorted(dependencies, key=lambda m: (m['dir'].replace(os.sep, '/'), m['Name'].lower())):
        directory = metadata['dir'].replace(os.sep, '/')
        version = known(metadata.get('Version'))
        revision_value = known(metadata.get('Revision'))

        def license_text(files=metadata.get('License File') or []):
            texts = []
            for path in files:
                try:
                    with open(path, encoding='utf-8', errors='replace') as f:
                        texts.append(f.read())
                except OSError:
                    pass
            return '\n\n'.join(texts)

        declared = document.license_expression(metadata.get('License'), metadata['Name'], license_text, is_spdx)
        comment = f'From {directory}'
        if version and revision_value:
            comment += f' at revision {revision_value}'
        package = document.add_package(
            f'SPDXRef-Package-{directory}', metadata['Name'], version=version or revision_value,
            location=download_location(metadata.get('URL')),
            homepage=None, license_declared=declared,
            refs=[cpe_ref(metadata.get('CPEPrefix'), version)], comment=comment)
        document.relate(distribution, 'CONTAINS', package)
    return to_json(finish(document.to_dict()))


CYCLONEDX_VERSION = '1.6'


def cyclonedx_entity(supplier):
    """An SPDX supplier or creator ("Organization: X") as a CycloneDX
    organizational entity."""
    match = re.fullmatch(r'(?:Organization|Person): (.+)', supplier or '')
    return {'name': match.group(1)} if match else None


def cyclonedx_licenses(expression, extracted):
    """A declared SPDX license expression as CycloneDX licenses. Without a
    LicenseRef it stays one identifier or expression. CycloneDX cannot carry a
    LicenseRef's text inside an expression, so a declaration with one lists
    each license separately instead, the LicenseRef by its name and text; such
    a list means every license applies, as Chromium's comma-separated License
    field does. Only identifiers in scripts/spdx-ids.txt, the CycloneDX
    schema's list, are given as IDs; any other is given as a name."""
    if not expression or expression in ('NOASSERTION', 'NONE'):
        return None
    terms = expression.split(' AND ')
    listed = spdx_ids()
    if not any(term.startswith('LicenseRef-') for term in terms):
        if len(terms) == 1 and terms[0] in listed.values():
            return [{'license': {'id': terms[0], 'acknowledgement': 'declared'}}]
        return [{'expression': expression, 'acknowledgement': 'declared'}]
    licenses = []
    for term in terms:
        if term.startswith('LicenseRef-'):
            info = extracted.get(term, {})
            license = {'name': info.get('name') or term}
            text = info.get('extractedText')
            if text and text != 'NOASSERTION':
                license['text'] = {'contentType': 'text/plain', 'content': text}
        elif term in listed.values():
            license = {'id': term}
        else:
            # "X WITH Y" is an expression, which a list of licenses cannot hold.
            license = {'name': term}
        license['acknowledgement'] = 'declared'
        licenses.append({'license': license})
    return licenses


def cyclonedx_component(package, extracted, kind='library'):
    """An SPDX package as a CycloneDX component."""
    component = {'type': kind, 'bom-ref': package['SPDXID']}
    supplier = cyclonedx_entity(package.get('supplier'))
    if supplier:
        component['supplier'] = supplier
    component['name'] = package['name']
    if package.get('versionInfo'):
        component['version'] = package['versionInfo']
    if package.get('comment'):
        component['description'] = package['comment']
    hashes = [{'alg': 'SHA-256', 'content': c['checksumValue']}
              for c in package.get('checksums', []) if c['algorithm'] == 'SHA256']
    if hashes:
        component['hashes'] = hashes
    licenses = cyclonedx_licenses(package.get('licenseDeclared'), extracted)
    if licenses:
        component['licenses'] = licenses
    for ref in package.get('externalRefs', []):
        if ref['referenceType'] == 'cpe23Type':
            component.setdefault('cpe', ref['referenceLocator'])
        elif ref['referenceType'] == 'purl':
            component.setdefault('purl', ref['referenceLocator'])
    references = []
    location = package.get('downloadLocation', 'NOASSERTION')
    if location not in ('NOASSERTION', 'NONE'):
        references.append({'type': 'vcs' if location.startswith('git+') else 'distribution', 'url': location})
    if package.get('homepage'):
        references.append({'type': 'website', 'url': package['homepage']})
    if references:
        component['externalReferences'] = references
    if package.get('packageFileName'):
        component['properties'] = [{'name': 'cef-distro:package-file', 'value': package['packageFileName']}]
    return component


def to_cyclonedx(document):
    """The CycloneDX 1.6 form of a finished SPDX document. The archive is the
    BOM's own component and what it contains are its components; the patches
    applied to CEF and Chromium become their pedigree. The serial number comes
    from the document's namespace and the archive's checksum, so the same
    document always gives the same bytes."""
    packages = {p['SPDXID']: p for p in document['packages']}
    extracted = {info['licenseId']: info for info in document.get('hasExtractedLicensingInfos', [])}
    root_id = document['documentDescribes'][0]
    relationships = document.get('relationships', [])
    contained = [r['relatedSpdxElement'] for r in relationships
                 if r['spdxElementId'] == root_id and r['relationshipType'] == 'CONTAINS']
    patched = {}
    for relationship in relationships:
        if relationship['relationshipType'] == 'PATCH_APPLIED':
            patched.setdefault(relationship['relatedSpdxElement'], []).append(packages[relationship['spdxElementId']])

    root = packages[root_id]
    checksum = next((c['checksumValue'] for c in root.get('checksums', [])), '')
    creators = document['creationInfo']['creators']
    metadata = {
        'timestamp': document['creationInfo']['created'],
        'lifecycles': [{'phase': 'build'}],
        'tools': {'components': [{'type': 'application', 'name': c.removeprefix('Tool: ')}
                                 for c in creators if c.startswith('Tool: ')]},
    }
    manufacturer = next((cyclonedx_entity(c) for c in creators if c.startswith('Organization: ')), None)
    if manufacturer:
        metadata['manufacturer'] = manufacturer
    metadata['component'] = cyclonedx_component(root, extracted)

    components = []
    for element in contained:
        kind = 'framework' if element in ('SPDXRef-Package-cef', 'SPDXRef-Package-chromium') else 'library'
        component = cyclonedx_component(packages[element], extracted, kind)
        patches = [{'type': 'unofficial', 'diff': {'url': f"{p['homepage']}/tree/{p['versionInfo']}/patches"}}
                   for p in patched.get(element, []) if p.get('homepage') and p.get('versionInfo')]
        if patches:
            component['pedigree'] = {'patches': patches, 'notes': '; '.join(
                f"Patched with {p['name']} at {p['versionInfo']}" for p in patched[element] if p.get('versionInfo'))}
        components.append(component)

    return {
        '$schema': f'http://cyclonedx.org/schema/bom-{CYCLONEDX_VERSION}.schema.json',
        'bomFormat': 'CycloneDX',
        'specVersion': CYCLONEDX_VERSION,
        'serialNumber': f"urn:uuid:{uuid.uuid5(uuid.NAMESPACE_URL, document['documentNamespace'] + '#' + checksum)}",
        'version': 1,
        'metadata': metadata,
        'components': components,
        'dependencies': [{'ref': root_id, 'dependsOn': contained}],
    }


def checkout(src, directory):
    """The repository and commit of a dependency gclient checked out from
    Chromium's DEPS, which its README.chromium records only as "DEPS". The
    repository can be Chromium's fork (ffmpeg's is), so it replaces the
    README's upstream URL."""
    for path in (os.path.join(src, directory), os.path.join(src, directory, 'src')):
        if not os.path.exists(os.path.join(path, '.git')):
            continue

        def git(*args, path=path):
            result = subprocess.run(['git', '-C', path, *args], capture_output=True, text=True, check=False)
            return result.stdout.strip() if result.returncode == 0 else ''

        revision, url = git('rev-parse', 'HEAD'), git('config', '--get', 'remote.origin.url')
        if re.fullmatch(r'[0-9a-f]{40}', revision) and re.fullmatch(r'https://[^\s]+', url):
            return revision, url
    return None


def discover(src, out_dir, gn_target):
    """Returns the shipped README.chromium metadata of every third-party
    directory gn_target depends on, using Chromium's licenses.py."""
    sys.path.insert(0, os.path.join(src, 'tools', 'licenses'))
    import licenses  # pylint: disable=import-error,import-outside-toplevel

    directories = licenses.FindThirdPartyDeps(out_dir, gn_target, src)
    if not directories:
        raise RuntimeError(f'No third-party dependencies found for {gn_target}')
    dependencies, problems = [], []
    for directory in directories:
        try:
            metadatas, errors = licenses.ParseDir(
                directory, src, require_license_file=True,
                optional_keys=list(licenses.OPTIONAL_FIELDS) + EXTRA_FIELDS)
        except licenses.LicenseError as error:
            problems.append(str(error).strip())
            continue
        problems += [e.strip() for e in errors]
        for metadata in metadatas:
            if metadata.get('Shipped') == licenses.NO:
                continue
            metadata['dir'] = directory
            if not known(metadata.get('Version')) and not known(metadata.get('Revision')):
                found = checkout(src, directory)
                if found:
                    metadata['Revision'], metadata['URL'] = found
            dependencies.append(metadata)
    allowlist = licenses.depot_tools_allowlist

    def is_spdx(token):
        return allowlist.is_allowed_spdx_license(token) or allowlist.is_open_source_license(token)

    return dependencies, problems, is_spdx


def summary(document):
    packages = document['packages']
    return (f"{len(packages)} packages, "
            f"{sum('versionInfo' in p for p in packages)} with a version, "
            f"{sum(any(r['referenceType'] == 'cpe23Type' for r in p.get('externalRefs', [])) for p in packages)} with a CPE, "
            f"{sum(any(r['referenceType'] == 'purl' for r in p.get('externalRefs', [])) for p in packages)} with a purl")


def finish_main(argv):
    parser = argparse.ArgumentParser(prog='sbom.py finish')
    for name in ('input', 'output', 'package-file', 'sha256'):
        parser.add_argument(f'--{name}', required=True)
    args = parser.parse_args(argv)
    if not re.fullmatch(r'[0-9a-f]{64}', args.sha256):
        parser.error('--sha256 must be a SHA-256 checksum')
    with open(args.input, encoding='utf-8') as f:
        document = finish(json.load(f))
    root = document['documentDescribes'][0]
    for package in document['packages']:
        if package['SPDXID'] == root:
            package['packageFileName'] = args.package_file
            package['checksums'] = [{'algorithm': 'SHA256', 'checksumValue': args.sha256}]
    with open(args.output, 'w', encoding='utf-8', newline='\n') as f:
        f.write(to_json(document))
    print(f'Wrote {args.output}: {summary(document)}')


def cyclonedx_problems(path):
    """Checks a CycloneDX document against its schema, and that its bom-refs
    are unique and its dependencies name components, which the schema does
    not check."""
    from cyclonedx.schema import SchemaVersion  # pylint: disable=import-outside-toplevel
    from cyclonedx.validation.json import JsonStrictValidator  # pylint: disable=import-outside-toplevel

    with open(path, encoding='utf-8') as f:
        text = f.read()
    document = json.loads(text)
    if document.get('specVersion') != CYCLONEDX_VERSION:
        return [f"specVersion is {document.get('specVersion')!r}, not {CYCLONEDX_VERSION}"]
    errors = JsonStrictValidator(SchemaVersion.V1_6).validate_str(text, all_errors=True)
    problems = [str(error) for error in (errors or [])]
    components = [document['metadata']['component']] + document.get('components', [])
    refs = [c['bom-ref'] for c in components]
    problems += [f'bom-ref {ref} is not unique' for ref in sorted({r for r in refs if refs.count(r) > 1})]
    for dependency in document.get('dependencies', []):
        for ref in [dependency['ref']] + dependency.get('dependsOn', []):
            if ref not in refs:
                problems.append(f'dependency {ref} names no component')
    return problems


def spdx_problems(path):
    from spdx_tools.spdx.parser.parse_anything import parse_file  # pylint: disable=import-outside-toplevel
    from spdx_tools.spdx.validation.document_validator import (  # pylint: disable=import-outside-toplevel
        validate_full_spdx_document)

    return [message.validation_message for message in validate_full_spdx_document(parse_file(path))]


def validate_main(paths):
    """Fails if spdx-tools, or for *.cdx.json the CycloneDX schema, finds any
    problem in one of the documents."""
    failed = False
    for path in paths:
        problems = cyclonedx_problems(path) if path.endswith('.cdx.json') else spdx_problems(path)
        for problem in problems:
            print(f'{path}: {problem}')
        failed |= bool(problems)
        if not problems:
            print(f'{path}: valid')
    sys.exit(1 if failed else 0)


def cyclonedx_main(argv):
    parser = argparse.ArgumentParser(prog='sbom.py cyclonedx')
    for name in ('input', 'output'):
        parser.add_argument(f'--{name}', required=True)
    args = parser.parse_args(argv)
    with open(args.input, encoding='utf-8') as f:
        bom = to_cyclonedx(finish(json.load(f)))
    with open(args.output, 'w', encoding='utf-8', newline='\n') as f:
        f.write(to_json(bom))
    print(f"Wrote {args.output}: {len(bom['components'])} components")


def main():
    if sys.argv[1:2] == ['finish']:
        return finish_main(sys.argv[2:])
    if sys.argv[1:2] == ['cyclonedx']:
        return cyclonedx_main(sys.argv[2:])
    if sys.argv[1:2] == ['validate']:
        return validate_main(sys.argv[2:])
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    for name in ('src', 'out-dir', 'gn-target', 'target', 'pins', 'revision', 'repository', 'created', 'output'):
        parser.add_argument(f'--{name}', required=True)
    args = parser.parse_args()
    src = os.path.abspath(args.src)
    with open(args.pins, encoding='utf-8') as f:
        pins = json.load(f)
    dependencies, problems, is_spdx = discover(src, os.path.abspath(args.out_dir), args.gn_target)
    for problem in problems:
        print(f'Skipped by licenses.py: {problem}')
    document = build_document(dependencies, pins, args.target, args.revision, args.repository, args.created, is_spdx)
    with open(args.output, 'w', encoding='utf-8', newline='\n') as f:
        f.write(document)
    print(f'Wrote {args.output}: {summary(json.loads(document))}, {len(problems)} metadata problems skipped')
    return None


if __name__ == '__main__':
    main()
