{{flutter_js}}
{{flutter_build_config}}

(() => {
  // web-front/scripts/pack-web.mjs 填：文件 → 内容哈希，以及自己站上的画图组件、字体放在哪。
  // 没打包过（flutter run、直接用 build/web）就是空的，全走默认。
  const packed = /*PACKED*/null;

  // 引擎按固定的名字取资源。给每个地址带上内容哈希，浏览器才能放心留着不再来问；内容变了
  // 地址跟着变，只重新下变了的那几个。
  if (packed) {
    const plain = window.fetch.bind(window), base = document.baseURI;
    window.fetch = (what, init) => {
      const url = typeof what === 'string' ? new URL(what, base).href : '';
      const hash = url.startsWith(base) && packed.hashes[url.slice(base.length)];
      return plain(hash ? url + '?v=' + hash : what, init);
    };
  }

  const opening = document.getElementById('opening');
  const say = opening.querySelector('span');
  const slow = setTimeout(() => { say.textContent = '第一次打开要下载几兆，网慢时请稍等'; }, 8000);
  let over = false;

  // 弱网下大文件常常下到一半断掉。已经下好的都在浏览器里，重来只补没下完的。
  const failed = () => {
    if (over) return;
    over = true;
    clearTimeout(slow);
    const tries = +(sessionStorage.getItem('opening') || 0) + 1;
    if (tries <= 4) {
      sessionStorage.setItem('opening', tries);
      say.textContent = '网络不稳，正在接着下载…';
      setTimeout(() => location.reload(), 1500 * tries);
    } else {
      sessionStorage.removeItem('opening');
      say.textContent = '没能打开，看看网络再试';
      const again = document.createElement('button');
      again.textContent = '再试一次';
      again.onclick = () => location.reload();
      opening.append(again);
    }
  };
  addEventListener('error', (e) => { if (e.target.tagName === 'SCRIPT') failed(); }, true);

  addEventListener('flutter-first-frame', () => {
    over = true;
    clearTimeout(slow);
    sessionStorage.removeItem('opening');
    opening.remove();
    // 只有 https 或本机才有这个；局域网的 http 地址靠浏览器自己的缓存。
    if (packed && navigator.serviceWorker) {
      // 名字单独放一行：和 register 写在一起的话，构建工具会认出来，往后面塞一个每次都变的号。
      const worker = 'flutter_service_worker.js';
      navigator.serviceWorker.register(worker)
        .then(() => navigator.serviceWorker.ready)
        .then((r) => r.active.postMessage(packed.page))
        .catch(() => {});
    }
  }, { once: true });

  Promise.resolve(_flutter.loader.load({ config: packed ? packed.config : {} })).catch(failed);
  if (window.flutterCanvasKitLoaded) window.flutterCanvasKitLoaded.catch(failed);
})();
