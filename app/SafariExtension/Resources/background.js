// #2951: passes the content script's two messages to the app's native handler, which checks them.
// Never logs: a message holds the challenge or the answer.
browser.runtime.onMessage.addListener((message, sender) => {
    if (sender.frameId !== 0 || !String(sender.url).startsWith("https://webauthn.io/")) return;
    return browser.runtime.sendNativeMessage("eu.illegible.prosperios", message);
});
