import SafariServices

/// #2951: where Safari hands over the extension's messages. All the checks are in `TrialHandler`.
/// Never logs: a message holds the challenge or the answer.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let message = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey]
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: TrialHandler(box: KeychainBox.shared).reply(to: message)]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
