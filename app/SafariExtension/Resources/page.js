// #2951: "Sign (page)", in the page's own world. The page can see and forge everything here.
(() => {
    "use strict";
    const call = globalThis.prosperTrialCall;
    delete globalThis.prosperTrialCall;
    // Safari before 18 ignores "world" and runs this in the extension's world: say so, never pass for the page's.
    const isolated = typeof browser === "object" && !!browser?.runtime?.id;
    document.addEventListener("prosper-trial-name", (named) => {
        const name = named.detail;
        document.addEventListener(`${name}-ask`, (event) => {
            const answer = (result) =>
                document.dispatchEvent(new CustomEvent(`${name}-answer`, { detail: JSON.stringify(result) }));
            if (isolated) return answer({ errorName: "NoMainWorld", errorMessage: "Needs iOS 18" });
            call(JSON.parse(event.detail)).then(answer);
        });
        document.dispatchEvent(new CustomEvent(`${name}-here`));   // whichever of the two scripts ran first
    }, { once: true });
    document.dispatchEvent(new CustomEvent("prosper-trial-hello"));
})();
