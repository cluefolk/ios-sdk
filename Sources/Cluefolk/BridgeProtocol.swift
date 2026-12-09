// Generated from bridge.schema.json, the Cluefolk bridge contract (sha256 607c626991002d8181d11f4cd5aa9ea94e052b6148ed28e9e7d343f239107bb4). Do not edit.

enum BridgeProtocol {
    static let protocolName = "cluefolk"
    static let version = 3
    static let schemaSHA256 = "607c626991002d8181d11f4cd5aa9ea94e052b6148ed28e9e7d343f239107bb4"
    static let nativeReady = "native.ready"
    static let nativeAuthRequired = "native.authRequired"
    static let nativeClose = "native.close"
    static let nativeUnreadCountChanged = "native.unreadCountChanged"
    static let nativeHistoryPage = "native.historyPage"
    static let nativeConversationCreated = "native.conversationCreated"
    static let nativeConversationStatusChanged = "native.conversationStatusChanged"
    static let nativeMessageSent = "native.messageSent"
    static let nativeOpenUrl = "native.openUrl"
    static let nativeDraftGet = "native.draftGet"
    static let nativeDraftPut = "native.draftPut"
    static let nativeImagePut = "native.imagePut"
    static let nativeImageGet = "native.imageGet"
    static let sdkBootstrap = "sdk.bootstrap"
    static let sdkAck = "sdk.ack"
    static let sdkError = "sdk.error"
    static let nativeRequests: Set<String> = ["native.ready", "native.authRequired", "native.close", "native.unreadCountChanged", "native.historyPage", "native.conversationCreated", "native.conversationStatusChanged", "native.messageSent", "native.openUrl", "native.draftGet", "native.draftPut", "native.imagePut", "native.imageGet"]
    static let conversationStatuses: Set<String> = ["new", "active", "awaiting_confirmation", "resolved"]
    static let navigationScreens: Set<String> = ["home", "chat"]
}
