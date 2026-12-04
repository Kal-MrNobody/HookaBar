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

// Wrap an EIP-1193 wallet: send only signing/account calls to the wallet (with minimal, clean tx params)
// and serve every read from a public RPC. Avoids MetaMask-mobile quirks ("could not coalesce error").
window.wrapWallet = function (eth, rpcUrl) {
  let id = 0;
  const WALLET = new Set(["eth_requestAccounts", "eth_accounts", "eth_chainId", "wallet_switchEthereumChain",
    "wallet_addEthereumChain", "personal_sign", "eth_signTypedData_v4", "eth_sendTransaction"]);
  return {
    on: (...a) => eth.on && eth.on(...a),
    removeListener: (...a) => eth.removeListener && eth.removeListener(...a),
    request: async ({ method, params }) => {
      if (method === "eth_sendTransaction") {
        const t = params[0];
        const clean = { from: t.from, data: t.data || "0x", value: t.value || "0x0" };
        if (t.to) clean.to = t.to;
        if (t.gas || t.gasLimit) clean.gas = t.gas || t.gasLimit;
        return eth.request({ method, params: [clean] });
      }
      if (WALLET.has(method)) return eth.request({ method, params });
      const r = await fetch(rpcUrl, { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params: params || [] }) });
      const j = await r.json();
      if (j.error) throw j.error;
      return j.result;
    },
  };
};
