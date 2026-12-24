// #2951: asks the app for its open question and, when there is one, puts a small panel on the page.
// Never logs: the challenge and the answers stay out of the console and any log.
(() => {
    "use strict";
    const call = globalThis.prosperTrialCall;
    delete globalThis.prosperTrialCall;

    // The way to page.js: a random event name, agreed on before the page's scripts run. In WebKit
    // page.js runs first; both orders work.
    const name = Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, "0")).join("");
    let hasPage = false;
    const tellName = () => document.dispatchEvent(new CustomEvent("prosper-trial-name", { detail: name }));
    document.addEventListener(`${name}-here`, () => { hasPage = true; }, { once: true });
    document.addEventListener("prosper-trial-hello", tellName, { once: true });
    tellName();

    const keys = ["errorName", "errorMessage", "type", "credentialId", "clientDataJSON",
        "authenticatorData", "signature", "userHandle", "publicKey"];

    const panel = () => {
        const host = document.createElement("div");
        host.style.cssText = "position:fixed;left:12px;right:12px;bottom:12px;z-index:2147483647";
        const box = document.createElement("div");
        box.style.cssText = "padding:14px;border-radius:14px;background:#1c1c1e;color:#fff;font:16px -apple-system;" +
            "box-shadow:0 4px 20px rgba(0,0,0,.4)";
        host.attachShadow({ mode: "closed" }).append(box);
        const add = (tag, text) => {
            const element = document.createElement(tag);
            element.textContent = text;
            element.style.cssText = "display:block;width:100%;margin:0 0 8px;font:inherit";
            box.append(element);
            return element;
        };
        const show = () => document.documentElement.append(host);
        if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", show, { once: true });
        else show();
        return add;
    };

    const open = (question) => {
        const add = panel();
        const status = add("div", "Prosper Passkey Trial");
        let link;
        let waiting = false;

        const send = async (op, world, result) => {
            const message = { kind: "result", id: question.id, op, world };
            for (const key of keys) message[key] = String(result?.[key] ?? "");
            let saved = false;
            try { saved = (await browser.runtime.sendMessage(message))?.saved === true; } catch {}
            status.textContent = !saved ? "Prosper did not take the answer. Go back to Prosper and open this page again."
                : message.errorName ? `${message.errorName}. Saved.` : "Done, go back to Prosper";
            if (saved && !link) {
                link = add("a", "Go Back to Prosper");
                link.href = "prosper://passkey-trial";
                link.style.color = "#64a8ff";
            }
        };
        const button = (title, tapped) => {
            const element = add("button", title);
            element.style.padding = "12px";
            // The page can make clicks of its own: only a real tap counts.
            element.addEventListener("click", (event) => { if (event.isTrusted) tapped(); });
        };
        const ask = (op) => ({ op, challenge: question.challenge, rpId: question.rpId });

        document.addEventListener(`${name}-answer`, (event) => {
            if (!waiting) return;
            waiting = false;
            let result;
            try { result = JSON.parse(event.detail); } catch { result = { errorName: "BadAnswer" }; }
            send("get", "main", result);
        });
        button("Make Test Passkey", () => { call(ask("create")).then((r) => send("create", "isolated", r)); });
        button("Sign (extension)", () => { call(ask("get")).then((r) => send("get", "isolated", r)); });
        button("Sign (page)", () => {
            if (!hasPage) return send("get", "main", { errorName: "NoMainWorld", errorMessage: "page.js did not run" });
            waiting = true;
            document.dispatchEvent(new CustomEvent(`${name}-ask`, { detail: JSON.stringify(ask("get")) }));
        });
    };

    browser.runtime.sendMessage({ kind: "ask" }).then(
        (reply) => { if (reply?.question) open(reply.question); },
        () => { panel()("div", "The Prosper extension runs here but could not reach the app."); });
})();
