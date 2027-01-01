import SafariServices

/// #3582: where Safari hands over the extension's messages. All the checks are in `HandoverHandler`.
/// Never logs: a message holds the question or the answer.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let message = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey]
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: HandoverHandler().reply(to: message)]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
