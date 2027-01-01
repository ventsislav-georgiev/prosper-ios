// #3582: on one plain page of a sign-in host, in the extension's own world: asks the app for its open question, shows a small panel
// and asks the passkey. Without a question, or a Check, nothing shows.
// The question and the answer stay in here and in the messages to the app: never in the page, an event, postMessage or a log.
(() => {
    "use strict";
    const tell = async (message) => {
        try { return (await browser.runtime.sendMessage(message)) ?? {}; } catch { return {}; }
    };
    const encode = (buffer) => buffer
        ? btoa(String.fromCharCode(...new Uint8Array(buffer))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
        : "";
    const decode = (text) =>
        Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

    const panel = (text) => {
        const host = document.createElement("div");
        host.style.cssText = "position:fixed;left:12px;right:12px;bottom:12px;z-index:2147483647";
        const box = document.createElement("div");
        box.setAttribute("role", "region");
        box.setAttribute("aria-label", "Prosper");
        box.style.cssText = "padding:14px;border-radius:14px;background:#1c1c1e;color:#fff;font:-apple-system-body;" +
            "box-shadow:0 4px 20px rgba(0,0,0,.4)";
        const line = document.createElement("div");
        line.setAttribute("role", "status");
        line.textContent = text;
        box.append(line);
        host.attachShadow({ mode: "closed" }).append(box);
        const show = () => document.documentElement.append(host);
        if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", show, { once: true });
        else show();
        return { box, say: (text) => { line.textContent = text; } };
    };

    const open = ({ q, rpId, challenge, keyIds, mac }) => {
        const { box, say } = panel(`Signing in on ${mac}`);
        let calls = 0;
        let isDone = false;

        const read = ({ rawId, response }) => ({
            keyId: encode(rawId),
            clientDataJSON: encode(response.clientDataJSON),
            authenticatorData: encode(response.authenticatorData),
            signature: encode(response.signature),
            userHandle: encode(response.userHandle),
        });
        const send = async (answer) => {
            if (isDone) return;
            isDone = true;
            button.remove();
            say("Sending to your Mac");
            if ((await tell({ kind: "answer", q, ...answer })).taken === true) {
                for (let n = 0; n < 20; n += 1) {
                    await new Promise((done) => setTimeout(done, 1000));
                    if ((await tell({ kind: "state", q })).sent === true) return say("Your Mac has it. You can go back.");
                }
            }
            say("Go back to Prosper to finish.");
        };
        const sign = () => {
            const mine = calls += 1;
            // A newer call ends the one before it: that is no answer of the person.
            const failed = () => { if (mine === calls && !isDone) tell({ kind: "failed", q }); };
            try {
                // No await before it: iOS may want the call inside the tap.
                navigator.credentials.get({ publicKey: {
                    challenge: decode(challenge), rpId, userVerification: "required",
                    allowCredentials: keyIds.map((id) => ({ type: "public-key", id: decode(id) })),
                } }).then(read).then(send, failed);
            } catch { failed(); }
        };

        const button = document.createElement("button");
        button.textContent = "Sign In";
        button.setAttribute("aria-label", `Sign in on ${mac} with your passkey`);
        button.style.cssText = "display:block;width:100%;margin:12px 0 0;padding:12px;font:inherit";
        // The page can make clicks of its own: only a real tap counts.
        button.addEventListener("click", (event) => { if (event.isTrusted) sign(); });
        box.append(button);

        // By itself once for each question: the app's handler counts, as a reload or a second tab does not know of the first.
        // WebKit refuses a page without focus, so the one call waits for it.
        const isInFront = () => document.visibilityState === "visible" && document.hasFocus();
        const callOnce = async () => {
            if (!isInFront()) return;
            document.removeEventListener("visibilitychange", callOnce);
            removeEventListener("focus", callOnce);
            if (calls === 0 && (await tell({ kind: "call", q })).call === true && calls === 0 && isInFront()) sign();
        };
        document.addEventListener("visibilitychange", callOnce);
        addEventListener("focus", callOnce);
        callOnce();
    };

    tell({ kind: "ask" }).then((reply) => {
        if (reply.check === true) panel("It works. Go back to Prosper.");
        else if (reply.q && reply.origin === location.origin) open(reply);
    });
})();
