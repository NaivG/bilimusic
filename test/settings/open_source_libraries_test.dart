import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/settings/logic/open_source_libraries.dart';

class _TestLicenseEntry extends LicenseEntry {
  const _TestLicenseEntry(this.packages, this.paragraphs);

  @override
  final List<String> packages;

  @override
  final List<LicenseParagraph> paragraphs;
}

void main() {
  test('按库名合并、去重并按大小写不敏感字典序排序', () async {
    final libraries = await collectOpenSourceLibraries(
      licenses: Stream<LicenseEntry>.fromIterable(const <LicenseEntry>[
        LicenseEntryWithLineBreaks(<String>['zeta'], 'Zeta license.'),
        LicenseEntryWithLineBreaks(<String>['Alpha', 'beta'], 'MIT License'),
        LicenseEntryWithLineBreaks(<String>['zeta'], 'Zeta license.'),
        LicenseEntryWithLineBreaks(<String>['zeta'], 'Additional notice.'),
      ]),
    );

    expect(libraries.map((library) => library.name).toList(), <String>[
      'Alpha',
      'beta',
      'zeta',
    ]);
    expect(libraries[0].licenseText, 'MIT License');
    expect(libraries[1].licenseText, 'MIT License');
    expect(libraries[2].licenseText, 'Zeta license.\n\nAdditional notice.');
  });

  test('保留段落缩进与居中信息，忽略空段落和空包名', () async {
    final libraries = await collectOpenSourceLibraries(
      licenses: Stream<LicenseEntry>.fromIterable(const <LicenseEntry>[
        _TestLicenseEntry(
          <String>[' indented ', ''],
          <LicenseParagraph>[
            LicenseParagraph('Title', LicenseParagraph.centeredIndent),
            LicenseParagraph('Body', 1),
            LicenseParagraph('   ', 0),
          ],
        ),
        _TestLicenseEntry(
          <String>['blank'],
          <LicenseParagraph>[LicenseParagraph('  ', 0)],
        ),
      ]),
    );

    expect(libraries.map((library) => library.name).toList(), <String>[
      'indented',
    ]);
    expect(libraries.single.licenseText, 'Title\n\n  Body');
  });
}
