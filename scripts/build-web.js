// Builds www/ (used by the Android/iPhone apps and by the public web version) from src/game.html.
const fs = require('fs'), path = require('path');
const root = path.join(__dirname, '..'), www = path.join(root, 'www');
const nm = p => path.join(root, 'node_modules', p);
fs.rmSync(www, { recursive: true, force: true });
fs.mkdirSync(path.join(www, 'fonts'), { recursive: true });
fs.mkdirSync(path.join(www, 'icons'), { recursive: true });

// fonts bundled so the app looks right offline
const faces = [];
const fontSets = [['Tajawal', '@fontsource/tajawal/files', 'tajawal', [400, 500, 700]],
                  ['Baloo Bhaijaan 2', '@fontsource/baloo-bhaijaan-2/files', 'baloo-bhaijaan-2', [500, 700, 800]]];
for (const [fam, dir, slug, weights] of fontSets) for (const w of weights) for (const sub of ['arabic', 'latin']) {
  const f = `${slug}-${sub}-${w}-normal.woff2`;
  fs.copyFileSync(nm(`${dir}/${f}`), path.join(www, 'fonts', f));
  const range = sub === 'arabic' ? 'U+0600-06FF,U+0750-077F,U+0870-088E,U+0890-0891,U+0898-08E1,U+08E3-08FF,U+200C-200E,U+2010-2011,U+204F,U+2E41,U+FB50-FDFF,U+FE70-FE74,U+FE76-FEFC'
                                 : 'U+0000-00FF,U+0131,U+0152-0153,U+02BB-02BC,U+02C6,U+02DA,U+02DC,U+0304,U+0308,U+0329,U+2000-206F,U+20AC,U+2122,U+2191,U+2193,U+2212,U+2215,U+FEFF,U+FFFD';
  faces.push(`@font-face{font-family:'${fam}';font-style:normal;font-weight:${w};font-display:swap;src:url(fonts/${f}) format('woff2');unicode-range:${range}}`);
}
fs.writeFileSync(path.join(www, 'fonts.css'), faces.join('\n'));

let game = fs.readFileSync(path.join(root, 'src', 'game.html'), 'utf8');
game = game.replace(/<link rel="preconnect"[^>]*>\s*/g, '')
           .replace(/<link rel="stylesheet" href="https:\/\/fonts\.googleapis\.com[^>]*>/, '<link rel="stylesheet" href="fonts.css">');

const head = `<!doctype html><html lang="ar" dir="rtl"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover,user-scalable=no">
<meta name="theme-color" content="#0E1626"><meta name="color-scheme" content="dark">
<meta name="mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="apple-mobile-web-app-title" content="Rijo">
<meta name="description" content="ذاكرة، أسئلة، سودوكو وخداع: العب وحدك أو مع أصدقائك">
<link rel="manifest" href="manifest.webmanifest"><link rel="icon" type="image/png" href="icons/icon-192.png"><link rel="apple-touch-icon" href="icons/icon-180.png">
<style>:root{padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)}body{margin:0;font:14px system-ui,sans-serif;-webkit-user-select:none;user-select:none;overscroll-behavior:none}input{-webkit-user-select:text;user-select:text}img{max-width:100%}[hidden]{display:none!important}</style>
<script>window.ZK_BUILD=${Number(process.env.APP_BUILD)||0}</script><script src="config.js"></script><script src="supabase.js"></script><script src="net.js"></script><script src="voice.js"></script>
</head><body>`;
fs.writeFileSync(path.join(www, 'index.html'), head + game + '</body></html>');
fs.copyFileSync(path.join(root, 'src', 'config.js'), path.join(www, 'config.js'));
fs.copyFileSync(path.join(root, 'src', 'net-supabase.js'), path.join(www, 'net.js'));
fs.copyFileSync(path.join(root, 'src', 'voice.js'), path.join(www, 'voice.js'));
fs.copyFileSync(nm('@supabase/supabase-js/dist/umd/supabase.js'), path.join(www, 'supabase.js'));
fs.copyFileSync(nm('xlsx/dist/xlsx.full.min.js'), path.join(www, 'xlsx.js'));
fs.copyFileSync(nm('qrcode-generator/qrcode.js'), path.join(www, 'qrcode.js'));
fs.copyFileSync(path.join(root, 'assets', 'map.json'), path.join(www, 'map.json'));   // world borders (Natural Earth, public domain) for the map game
fs.copyFileSync(path.join(root, 'assets', 'qpack.json'), path.join(www, 'qpack.json'));   // the big question pack
fs.copyFileSync(path.join(root, 'assets', 'shapes.json'), path.join(www, 'shapes.json'));   // country outlines for the picture games
for (const f of fs.readdirSync(path.join(root, 'assets', 'web'))) fs.copyFileSync(path.join(root, 'assets', 'web', f), path.join(www, 'icons', f));
fs.writeFileSync(path.join(www, 'manifest.webmanifest'), JSON.stringify({
  name: 'Rijo', short_name: 'Rijo', lang: 'ar', dir: 'rtl', start_url: './', scope: './',
  display: 'standalone', orientation: 'portrait', background_color: '#0E1626', theme_color: '#0E1626',
  icons: [{ src: 'icons/icon-192.png', sizes: '192x192', type: 'image/png' }, { src: 'icons/icon-512.png', sizes: '512x512', type: 'image/png' },
          { src: 'icons/icon-maskable-512.png', sizes: '512x512', type: 'image/png', purpose: 'maskable' }]
}, null, 1));
fs.writeFileSync(path.join(www, '.nojekyll'), '');

// AdMob: copy the app ids from config.js into the Android manifest and the iPhone Info.plist (Google's sample ids until
// real ones are set, so the app never crashes), and publish app-ads.txt on the website once the publisher id is known
{ const cfgTxt = fs.readFileSync(path.join(root, 'src', 'config.js'), 'utf8'), win = {}; new Function('window', cfgTxt)(win);
  const ad = (win.ZK_CONFIG || {}).admob || {}, real = v => typeof v === 'string' && /^ca-app-pub-\d+~\d+$/.test(v);
  const andId = real(ad.android && ad.android.app) ? ad.android.app : 'ca-app-pub-3940256099942544~3347511713';
  const iosId = real(ad.ios && ad.ios.app) ? ad.ios.app : 'ca-app-pub-3940256099942544~1458002511';
  const man = path.join(root, 'android', 'app', 'src', 'main', 'AndroidManifest.xml');
  if (fs.existsSync(man)) fs.writeFileSync(man, fs.readFileSync(man, 'utf8').replace(/(com\.google\.android\.gms\.ads\.APPLICATION_ID" android:value=")[^"]*/, '$1' + andId));
  const pl = path.join(root, 'ios', 'App', 'App', 'Info.plist');
  if (fs.existsSync(pl)) fs.writeFileSync(pl, fs.readFileSync(pl, 'utf8').replace(/(<key>GADApplicationIdentifier<\/key>\s*<string>)[^<]*/, '$1' + iosId));
  if (/^pub-\d+$/.test(ad.publisher || '')) fs.writeFileSync(path.join(www, 'app-ads.txt'), `google.com, ${ad.publisher}, DIRECT, f08c47fec0942fa0\n`); }
console.log('www built');
