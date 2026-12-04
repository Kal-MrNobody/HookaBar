// Robust wallet discovery: window.ethereum (possibly injected late) or EIP-6963 announced providers.
(function () {
  const announced = [];
  window.addEventListener("eip6963:announceProvider", (e) => announced.push(e.detail));
  const ask = () => window.dispatchEvent(new Event("eip6963:requestProvider"));
  ask();

  function pick() {
    const mm = announced.find((d) => /metamask/i.test(d.info?.name || "") || d.info?.rdns === "io.metamask");
    if (mm) return mm.provider;
    if (window.ethereum) return window.ethereum;
    if (announced.length) return announced[0].provider;
    return null;
  }

  window.getWallet = function (timeoutMs = 4000) {
    return new Promise((resolve) => {
      const found = pick();
      if (found) return resolve(found);
      const start = Date.now();
      window.addEventListener("ethereum#initialized", () => resolve(pick()), { once: true });
      const t = setInterval(() => {
        ask();
        const p = pick();
        if (p || Date.now() - start > timeoutMs) { clearInterval(t); resolve(p); }
      }, 200);
    });
  };

  window.addEventListener("load", async () => {
    const p = await window.getWallet();
    if (p) return;
    const link = "https://metamask.app.link/dapp/" + location.host + location.pathname;
    const bar = document.createElement("div");
    bar.style.cssText = "position:sticky;top:0;z-index:99;background:#f6851b;color:#fff;padding:12px 16px;font:600 14px system-ui;text-align:center";
    bar.innerHTML = 'No wallet detected in this browser. <a href="' + link + '" style="color:#fff;text-decoration:underline">🦊 Open this page in the MetaMask app</a>';
    document.body.prepend(bar);
  });
})();
