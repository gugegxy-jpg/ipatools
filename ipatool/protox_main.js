// ============================================================
//  ProtoX 默认脚本模板
//  放到 iOS App 沙盒：Documents/ProtoX/main.js
//  改完在面板点「重载脚本」立即生效（不用重装 IPA）
// ============================================================

ipat.log('[ProtoX JS] onLoad, ver=' + ipat.version);

// 重发规则：按需打开，match 用小写 hex 子串（不带 0x、不留空格）
// dir: 'up'=上行 / 'down'=下行 / 'any'=不限
// delayMs: 延迟重发毫秒；times: 最多重发次数（不填=不限）
var rules = [
  // { name:'replay-login', match:'abcdef0123', dir:'up', delayMs:300, times:1 },
];

var replayCount = 0;

function replay(p, rule) {
  if (rule.times != null && replayCount >= rule.times) return;
  function fire() {
    var ok = ipat.sendRaw(p.fd, p.hex);
    replayCount++;
    ipat.log('[replay] ' + rule.name + ' fd=' + p.fd + ' ' + (ok ? 'OK' : 'FAIL'));
  }
  if (rule.delayMs > 0) {
    var tid = ipat.setInterval(function () { ipat.clearInterval(tid); fire(); }, rule.delayMs);
  } else {
    fire();
  }
}

// 每抓到一个包调用一次
ipat.onPacket = function (p) {
  var preview = p.hex.length > 160 ? p.hex.substring(0, 160) + '...' : p.hex;
  ipat.log('[' + p.dir + '] fd=' + p.fd + ' len=' + p.len + ' ' + preview);

  for (var i = 0; i < rules.length; i++) {
    var r = rules[i];
    if (r.dir && r.dir !== 'any' && r.dir !== p.dir) continue;
    if (r.match && p.hex.indexOf(String(r.match).toLowerCase()) < 0) continue;
    replay(p, r);
  }
};

// 脚本加载完成后可选自定义逻辑
ipat.onLoad = function () {
  ipat.toast('ProtoX JS 已加载');
};
