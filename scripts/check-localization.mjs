import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { execFileSync } from 'node:child_process';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(path.resolve(root, '../Atlos/talos/package.json'));
const { IntlMessageFormat } = require('intl-messageformat');
const bundle = JSON.parse(fs.readFileSync(path.join(root, 'OEMiOS/Resources/Assets/localization.json')));
const appUI = JSON.parse(fs.readFileSync(path.join(root, 'scripts/localization/app-ui.json')));
for (const [locale, catalog] of Object.entries(bundle.catalogs)) {
  for (const [key, fallback] of Object.entries(appUI['en-US'])) {
    if (catalog.ui[key] !== (appUI[locale]?.[key] ?? fallback)) {
      throw new Error(`App localization fallback mismatch: ${locale}/${key}`);
    }
  }
}
const cases = [];
if (bundle.languages.length !== 22) throw new Error('Expected the full 22-language catalog');
for (const [locale, catalog] of Object.entries(bundle.catalogs)) {
  for (const [key, template] of Object.entries(catalog.ui)) {
    if (!/\{[^{}]*,/.test(template)) continue;
    for (const count of [0, 1, 2, 3, 5, 11, 21, 101, 1000000]) {
      for (const kind of ['comment', 'image', 'submission']) {
        for (const hasPoint of ['yes', 'no']) {
          const values = { count, kind, hasPoint, subject: catalog.ui['notification.subject.' + kind], subjectCap: 'Subject', point: hasPoint === 'yes' ? 'Point' : '' };
          const formatter = new IntlMessageFormat(template, locale, undefined, { ignoreTag: true });
          cases.push({ locale, template, key, values: Object.fromEntries(Object.entries(values).map(([key, value]) => [key, String(value)])), expected: formatter.format(values) });
        }
      }
    }
  }
}
const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'oem-locales-'));
try {
  fs.writeFileSync(path.join(directory, 'cases.json'), JSON.stringify(cases));
  const swift = fs.readFileSync(path.join(root, 'OEMiOS/Shared/MessageFormat.swift'), 'utf8');
  fs.writeFileSync(path.join(directory, 'main.swift'), swift + `
struct Case: Decodable { let locale: String; let template: String; let key: String; let values: [String:String]; let expected: String }
let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
var failures = 0
for test in cases {
    let actual = MessageFormat.render(test.template, locale: test.locale, values: test.values)
    if actual != test.expected {
        failures += 1
        if failures <= 8 { print(test.locale, test.key, test.values["count"]!, "actual", actual, "expected", test.expected) }
    }
}
print("Localization parity:", cases.count, "cases,", failures, "failures")
if failures > 0 { exit(1) }
`);
  execFileSync('swift', [path.join(directory, 'main.swift'), path.join(directory, 'cases.json')], { stdio: 'inherit' });
} finally {
  fs.rmSync(directory, { recursive: true, force: true });
}
