"""Checks the SPDX document scripts/sbom.py builds from README.chromium metadata."""
import json
import os
import re
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'scripts'))
import sbom  # noqa: E402

PINS = {
    'cef_version': '156.0.31+ge603d97+chromium-156.0.8078.100',
    'cef_commit': 'e' * 40,
    'chromium_tag': '156.0.8078.100',
    'chromium_commit': 'c' * 40,
}
SPDX = {'BSD-3-Clause', 'MIT', 'Apache-2.0', 'ISC', 'Zlib'}
try:
    import spdx_tools  # noqa: F401  pylint: disable=unused-import
    VALIDATOR = True
except ImportError:
    VALIDATOR = False


def is_spdx(token):
    return token.lower() in {s.lower() for s in SPDX}


class SbomTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.license = os.path.join(self.temp.name, 'LICENSE')
        with open(self.license, 'w', encoding='utf-8') as f:
            f.write('Copyright Example. All rights reserved.')

    def tearDown(self):
        self.temp.cleanup()

    def build(self, dependencies):
        text = sbom.build_document(dependencies, PINS, 'linux-x64', 'a' * 40, 'owner/cef-distro',
                                   '2026-11-30T00:00:00Z', is_spdx)
        return json.loads(text)

    def test_document(self):
        document = self.build([
            {'Name': 'zlib', 'dir': 'third_party/zlib', 'URL': 'https://github.com/madler/zlib',
             'Version': '1.3.1', 'Revision': 'f' * 40, 'CPEPrefix': 'cpe:/a:zlib:zlib',
             'License': 'Zlib-Custom, MIT', 'License File': [self.license], 'Shipped': 'yes'},
            {'Name': 'sqlite', 'dir': 'third_party/sqlite', 'URL': 'see https://sqlite.org/ please',
             'Version': '3.50.0', 'CPEPrefix': 'cpe:2.3:a:sqlite:sqlite',
             'License': 'LicenseRef-Blessing', 'License File': [self.license], 'Shipped': 'yes'},
            {'Name': 'serde', 'dir': 'third_party/rust/serde/v1', 'URL': 'N/A', 'Version': '1.0.219',
             'License': 'Apache-2.0, MIT', 'License File': [self.license], 'Shipped': 'yes'},
            {'Name': 'serde', 'dir': 'third_party/rust/serde/v2', 'Version': 'N/A', 'Revision': 'b' * 40,
             'License': 'MIT', 'License File': [self.license], 'Shipped': 'yes'},
            {'Name': 'no license', 'dir': 'third_party/empty', 'License': '', 'License File': [], 'Shipped': 'yes'},
            {'Name': 'ffmpeg', 'dir': 'third_party/ffmpeg', 'URL': 'https://git.ffmpeg.org/ffmpeg.git',
             'Version': 'DEPS', 'CPEPrefix': 'cpe:/a:ffmpeg:ffmpeg',
             'License': 'MIT, GPL-2.0-with-autoconf-exception, LGPL-2.1+', 'License File': [self.license]},
            {'Name': 'libvpx', 'dir': 'third_party/libvpx', 'URL': 'https://chromium.googlesource.com/webm/libvpx',
             'Version': 'N/A', 'Revision': 'd' * 40, 'CPEPrefix': 'cpe:/a:webmproject:libvpx:1.17.0',
             'License': 'BSD-3-Clause', 'License File': [self.license]},
            {'Name': 'fiat', 'dir': 'third_party/fiat', 'URL': 'https://github.com/mit-plv/fiat-crypto',
             'Version': 'git (see METADATA)', 'License': 'MIT', 'License File': [self.license]},
        ])
        self.assertEqual(document['spdxVersion'], 'SPDX-2.3')
        self.assertEqual(document['name'], 'cef-156.0.31-linux-x64')
        self.assertEqual(document['documentNamespace'],
                         'https://github.com/owner/cef-distro/spdx/cef-156.0.31-linux-x64-' + 'a' * 40)
        packages = {p['SPDXID']: p for p in document['packages']}
        self.assertEqual(len(packages), len(document['packages']), 'SPDXIDs must be unique')
        for package in document['packages']:
            for field in ('SPDXID', 'name', 'downloadLocation', 'licenseConcluded', 'licenseDeclared', 'copyrightText'):
                self.assertIn(field, package)
            self.assertRegex(package['SPDXID'], r'^SPDXRef-[A-Za-z0-9.-]+$')
        root = document['documentDescribes'][0]
        self.assertEqual(packages[root]['name'], 'cef-156.0.31-linux-x64')

        zlib = packages['SPDXRef-Package-third-party-zlib']
        self.assertEqual(zlib['versionInfo'], '1.3.1')
        self.assertEqual([r['referenceLocator'] for r in zlib['externalRefs']],
                         ['cpe:2.3:a:zlib:zlib:1.3.1:*:*:*:*:*:*:*', 'pkg:github/madler/zlib@' + 'f' * 40])
        self.assertRegex(zlib['licenseDeclared'], r'^LicenseRef-zlib-Zlib-Custom AND MIT$')
        self.assertIn('revision ' + 'f' * 40, zlib['comment'])
        sqlite = packages['SPDXRef-Package-third-party-sqlite']
        self.assertEqual(sqlite['downloadLocation'], 'https://sqlite.org/')
        self.assertEqual(sqlite['externalRefs'][0]['referenceLocator'],
                         'cpe:2.3:a:sqlite:sqlite:3.50.0:*:*:*:*:*:*:*')
        serde = packages['SPDXRef-Package-third-party-rust-serde-v1']
        self.assertEqual(serde['downloadLocation'], 'NOASSERTION')
        self.assertEqual(serde['licenseDeclared'], 'Apache-2.0 AND MIT')
        self.assertIn({'referenceCategory': 'PACKAGE-MANAGER', 'referenceType': 'purl',
                       'referenceLocator': 'pkg:cargo/serde@1.0.219'}, serde['externalRefs'])
        serde2 = packages['SPDXRef-Package-third-party-rust-serde-v2']
        self.assertEqual(serde2['versionInfo'], 'b' * 40)
        self.assertNotIn('externalRefs', serde2)
        self.assertEqual(packages['SPDXRef-Package-third-party-empty']['licenseDeclared'], 'NOASSERTION')
        chromium = packages['SPDXRef-Package-chromium']
        self.assertEqual(chromium['externalRefs'][0]['referenceLocator'],
                         'cpe:2.3:a:google:chrome:156.0.8078.100:*:*:*:*:*:*:*')
        self.assertEqual(chromium['supplier'], 'Organization: The Chromium Authors')
        self.assertEqual(packages['SPDXRef-Package-cef']['supplier'],
                         'Organization: Chromium Embedded Framework Authors')
        self.assertEqual(packages[root]['supplier'], 'Organization: owner')
        self.assertEqual(document['creationInfo']['creators'][0], 'Organization: owner')
        # A DEPS placeholder is no version, and a CPE without a version is left out.
        ffmpeg = packages['SPDXRef-Package-third-party-ffmpeg']
        self.assertNotIn('versionInfo', ffmpeg)
        self.assertNotIn('externalRefs', ffmpeg)
        # Deprecated SPDX identifiers become their current expressions.
        self.assertEqual(ffmpeg['licenseDeclared'],
                         'MIT AND GPL-2.0-only WITH Autoconf-exception-2.0 AND LGPL-2.1-or-later')
        libvpx = packages['SPDXRef-Package-third-party-libvpx']
        self.assertEqual([r['referenceLocator'] for r in libvpx['externalRefs']], [
            'cpe:2.3:a:webmproject:libvpx:1.17.0:*:*:*:*:*:*:*',
            'pkg:generic/libvpx@' + 'd' * 40 + '?vcs_url=git%2Bhttps%3A%2F%2Fchromium.googlesource.com%2Fwebm%2Flibvpx%40'
            + 'd' * 40])
        self.assertNotIn('versionInfo', packages['SPDXRef-Package-third-party-fiat'])

        # Every LicenseRef used is defined with its text, and every relationship resolves.
        defined = {info['licenseId']: info for info in document['hasExtractedLicensingInfos']}
        for package in document['packages']:
            for ref in re.findall(r'LicenseRef-[A-Za-z0-9.-]+', package['licenseDeclared']):
                self.assertIn(ref, defined)
                self.assertIn('Copyright Example', defined[ref]['extractedText'])
        ids = set(packages) | {'SPDXRef-DOCUMENT'}
        for relationship in document['relationships']:
            self.assertIn(relationship['spdxElementId'], ids)
            self.assertIn(relationship['relatedSpdxElement'], ids)
        contained = {r['relatedSpdxElement'] for r in document['relationships']
                     if r['spdxElementId'] == root and r['relationshipType'] == 'CONTAINS'}
        self.assertEqual(contained, set(packages) - {root, 'SPDXRef-Package-cef-distro-patches'})

    def test_finish(self):
        # A document as an earlier sbom.py wrote it: CPE 2.2, a DEPS version,
        # a deprecated license, no suppliers or package URLs.
        document = self.build([])
        document['creationInfo']['creators'] = ['Tool: cef-distro scripts/sbom.py']
        for package in document['packages']:
            package.pop('supplier', None)
        document['packages'] += [
            {'SPDXID': 'SPDXRef-Package-third-party-a', 'name': 'a', 'versionInfo': 'DEPS',
             'downloadLocation': 'https://github.com/o/a', 'filesAnalyzed': False, 'licenseConcluded': 'NOASSERTION',
             'licenseDeclared': 'gpl-2.0-with-autoconf-exception AND MIT', 'copyrightText': 'NOASSERTION',
             'comment': 'From third_party/a',
             'externalRefs': [{'referenceCategory': 'SECURITY', 'referenceType': 'cpe23Type',
                               'referenceLocator': 'cpe:2.3:a:o:a:DEPS:*:*:*:*:*:*:*'}]},
            {'SPDXID': 'SPDXRef-Package-third-party-b', 'name': 'b', 'versionInfo': '2.0',
             'downloadLocation': 'https://github.com/O/B.git', 'filesAnalyzed': False,
             'licenseConcluded': 'NOASSERTION', 'licenseDeclared': 'MIT', 'copyrightText': 'NOASSERTION',
             'comment': 'From third_party/b at revision ' + 'e' * 40,
             'externalRefs': [{'referenceCategory': 'SECURITY', 'referenceType': 'cpe22Type',
                               'referenceLocator': 'cpe:/a:o:b:2.0'}]},
        ]
        finished = sbom.finish(json.loads(json.dumps(document)))
        self.assertEqual(finished['creationInfo']['creators'][0], 'Organization: owner')
        packages = {p['SPDXID']: p for p in finished['packages']}
        a, b = packages['SPDXRef-Package-third-party-a'], packages['SPDXRef-Package-third-party-b']
        self.assertNotIn('versionInfo', a)
        self.assertNotIn('externalRefs', a)
        self.assertEqual(a['licenseDeclared'], 'GPL-2.0-only WITH Autoconf-exception-2.0 AND MIT')
        self.assertEqual([r['referenceLocator'] for r in b['externalRefs']],
                         ['cpe:2.3:a:o:b:2.0:*:*:*:*:*:*:*', 'pkg:github/o/b@' + 'e' * 40])
        self.assertEqual(packages['SPDXRef-Package-chromium']['supplier'], 'Organization: The Chromium Authors')
        # Finishing again changes nothing.
        self.assertEqual(sbom.finish(json.loads(json.dumps(finished))), finished)

    def test_finish_command(self):
        source = os.path.join(self.temp.name, 'candidate.spdx.json')
        output = os.path.join(self.temp.name, 'package.spdx.json')
        with open(source, 'w', encoding='utf-8') as f:
            json.dump(self.build([]), f)
        sbom.finish_main(['--input', source, '--output', output, '--package-file', 'cef.tar.gz', '--sha256', '0' * 64])
        with open(output, encoding='utf-8') as f:
            root = json.load(f)['packages'][0]
        self.assertEqual(root['packageFileName'], 'cef.tar.gz')
        self.assertEqual(root['checksums'], [{'algorithm': 'SHA256', 'checksumValue': '0' * 64}])

    @unittest.skipUnless(VALIDATOR, 'spdx-tools is not installed')
    def test_valid_spdx(self):
        path = os.path.join(self.temp.name, 'document.spdx.json')
        with open(path, 'w', encoding='utf-8') as f:
            json.dump(self.build([
                {'Name': 'ffmpeg', 'dir': 'third_party/ffmpeg', 'Version': 'DEPS',
                 'License': 'MIT, GPL-2.0-with-autoconf-exception, Custom', 'License File': [self.license]},
                {'Name': 'zlib', 'dir': 'third_party/zlib', 'URL': 'https://github.com/madler/zlib', 'Version': '1.3.1',
                 'CPEPrefix': 'cpe:/a:zlib:zlib', 'License': 'Zlib', 'License File': [self.license]},
            ]), f)
        with self.assertRaises(SystemExit) as exit_code:
            sbom.validate_main([path])
        self.assertEqual(exit_code.exception.code, 0)

    def test_same_input_same_output(self):
        dependency = {'Name': 'a', 'dir': 'third_party/a', 'License': 'MIT', 'License File': [self.license]}
        self.assertEqual(self.build([dependency]), self.build([dict(dependency)]))

    def test_cpe(self):
        self.assertIsNone(sbom.cpe_ref('unknown', '1.0'))
        self.assertIsNone(sbom.cpe_ref('cpe:2.3:a', '1.0'))
        self.assertEqual(sbom.cpe_ref('cpe:/a:x:y:2.0', '1.0')['referenceLocator'], 'cpe:2.3:a:x:y:2.0:*:*:*:*:*:*:*')
        self.assertEqual(sbom.cpe_ref('cpe:/a:x%21:y', '1.0')['referenceLocator'],
                         'cpe:2.3:a:x\\!:y:1.0:*:*:*:*:*:*:*')
        # Without a version a CPE would match every vulnerability of the product.
        self.assertIsNone(sbom.cpe_ref('cpe:/a:x:y', 'not a version'))
        self.assertIsNone(sbom.cpe_ref('cpe:2.3:a:x:y', None))
        self.assertIsNone(sbom.cpe_ref('cpe:2.3:a:x:y:DEPS', None))


if __name__ == '__main__':
    unittest.main()
