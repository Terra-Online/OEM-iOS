import { readFile, writeFile, mkdir, cp } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { SUPPORTED_LANGS, FULL_LANGS, LANG_NATIVE_LABELS, getLangDisplayCode, getLocaleContentCandidates } from '../../Atlos/talos/src/lib/i18n/lang.ts';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = path.resolve(root, '../Atlos/talos/src');
const destination = path.join(root, 'OEMiOS/Resources/Assets');
const read = async p => JSON.parse(await readFile(path.join(source, p), 'utf8'));
function flatten(object, prefix = '', output = {}) {
  for (const [key, value] of Object.entries(object)) {
    const name = prefix ? `${prefix}.${key}` : key;
    if (typeof value === 'string') output[name] = value;
    else if (value && typeof value === 'object') flatten(value, name, output);
  }
  return output;
}
// App-only controls share the bundled lookup and English fallback contract.
const appUI = JSON.parse(await readFile(path.join(root, 'scripts/localization/app-ui.json'), 'utf8'));
const fallback = flatten(await read('locale/data/ui/en-US.json'));
const userHubFallback = flatten((await read('../apps/user-hub/src/locale/data/ui/en-US.json')).userHub, 'userHub');
const catalogs = {};
for (const language of SUPPORTED_LANGS) {
  const contentLanguage = FULL_LANGS.includes(language) ? getLocaleContentCandidates(language).at(-1) : 'en-US';
  catalogs[language] = {
    ui: {
      ...fallback,
      ...appUI['en-US'],
      ...(appUI[language] ?? {}),
      ...flatten(await read(`locale/data/ui/${language}.json`)),
      ...userHubFallback,
      ...flatten((await read(`../apps/user-hub/src/locale/data/ui/${language}.json`)).userHub, 'userHub'),
    },
    game: flatten(await read(`locale/data/game/${contentLanguage}.json`)),
    region: flatten(await read(`locale/data/region/${contentLanguage}.json`)),
    contentLanguage,
  };
}
await mkdir(destination, { recursive: true });
await writeFile(path.join(destination, 'localization.json'), JSON.stringify({
  languages: SUPPORTED_LANGS.map(id => ({ id, label: LANG_NATIVE_LABELS[id], code: getLangDisplayCode(id), full: FULL_LANGS.includes(id) })),
  catalogs,
}));
for (const name of ['UD_ShinGo/UDShinGo_JP_DB.otf', 'UD_ShinGo/UDShinGo_JP_M.otf', 'UD_ShinGo/UDShinGo_HK_DB.ttf', 'Fedra/FedraSansPro-Book.ttf']) {
  await cp(path.join(source, 'assets/fonts_original', name), path.join(destination, 'Fonts', path.basename(name)));
}
// The web registers overlapping PostScript names as separate CSS faces. Give the
// native copies unique family names so registering one does not replace another.
for (const [file, family] of [['NWDemiBold+Grek+Cyrl.otf', 'OEMCyrillic'], ['NWMed+Viet.otf', 'OEMVietnamese']]) {
  execFileSync('python3', ['-c', `from fontTools.ttLib import TTFont
import sys
font=TTFont(sys.argv[1])
font.flavor=None
for record in font['name'].names:
 if record.nameID in (1,3,4,6,16): record.string=sys.argv[3].encode(record.getEncoding())
font.save(sys.argv[2])`, path.join(source, 'assets/fonts/Novecento', file.replace('.otf', '.woff2')), path.join(destination, 'Fonts', family + '.otf'), family]);
}
console.log(`Bundled ${SUPPORTED_LANGS.length} UI languages and their original game/region fallback mappings.`);

for (const [folder, name] of [['Harmony', 'HMSans'], ['UD_ShinGo', 'LangOrigin']]) {
  execFileSync('python3', ['-c', 'from fontTools.ttLib import TTFont; import sys; f=TTFont(sys.argv[1]); f.flavor=None; f.save(sys.argv[2])', path.join(source, 'assets/fonts', folder, name + '.woff2'), path.join(destination, 'Fonts', name + '.otf')]);
}
