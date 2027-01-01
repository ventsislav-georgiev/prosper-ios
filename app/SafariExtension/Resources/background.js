// #3582: passes the content script's messages to the app's native handler, with the address of the page they come from.
// Only for the pages of the manifest. Never logs: a message holds the question or the answer.
const pages = browser.runtime.getManifest().content_scripts[0].matches;
browser.runtime.onMessage.addListener((message, sender) => {
    const page = String(sender.url);
    if (sender.frameId !== 0 || !pages.includes(page.split(/[?#]/)[0])) return;
    return browser.runtime.sendNativeMessage("eu.illegible.prosperios", { ...message, page });
});
