// Run after editing web/index.html: npm run embed
const fs=require('fs'),p=require('path').join(__dirname,'..');
fs.writeFileSync(p+'/html.js','// Generated from web/index.html by npm run embed\nexport default '+JSON.stringify(fs.readFileSync(p+'/web/index.html','utf8')).replace(/\u2028/g,'\\u2028').replace(/\u2029/g,'\\u2029')+';\n');
