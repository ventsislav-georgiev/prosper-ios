// #2951: the passkey call itself, the same in the extension's own world (content.js) and the page's
// (page.js). Each takes it and removes it from the global object before the page's scripts run.
globalThis.prosperTrialCall = (question) => {
    const encode = (buffer) => buffer
        ? btoa(String.fromCharCode(...new Uint8Array(buffer))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
        : "";
    const decode = (text) =>
        Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
    const random = (count) => crypto.getRandomValues(new Uint8Array(count));
    const empty = {
        errorName: "", errorMessage: "", type: "", credentialId: "", clientDataJSON: "",
        authenticatorData: "", signature: "", userHandle: "", publicKey: "",
    };
    const failed = (error) => ({
        ...empty,
        errorName: String(error?.name || "Error").slice(0, 100),
        errorMessage: String(error?.message || "").slice(0, 500),
    });
    const answered = (credential) => {
        const response = credential.response;
        return {
            ...empty,
            type: String(credential.type),
            credentialId: encode(credential.rawId),
            clientDataJSON: encode(response.clientDataJSON),
            authenticatorData: encode(response.authenticatorData ?? response.getAuthenticatorData?.()),
            signature: encode(response.signature),
            userHandle: encode(response.userHandle),
            publicKey: encode(response.getPublicKey?.()),
        };
    };
    try {
        const challenge = decode(question.challenge);
        // No await before these: WebKit wants the call inside the tap.
        const call = question.op === "create"
            ? navigator.credentials.create({ publicKey: {
                challenge,
                rp: { id: question.rpId, name: "Prosper Passkey Trial" },
                user: { id: random(16), name: "prosper-trial", displayName: "Prosper Trial" },
                pubKeyCredParams: [{ type: "public-key", alg: -7 }],
                authenticatorSelection: {
                    authenticatorAttachment: "platform", residentKey: "required",
                    requireResidentKey: true, userVerification: "required",
                },
                attestation: "none",
            } })
            : navigator.credentials.get({ publicKey: {
                challenge, rpId: question.rpId, allowCredentials: [], userVerification: "required",
            } });
        return call.then(answered).catch(failed);
    } catch (error) {
        return Promise.resolve(failed(error));
    }
};
