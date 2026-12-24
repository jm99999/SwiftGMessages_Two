import Foundation
import GMProto
import LibGM
import SwiftUI
import Testing
@testable import SwiftGMessages

// In an extension so that these don't run at the same time as the others: they share UserDefaults.
extension GMBackendComplianceTests {
    /// A model with a mock phone, and the notifications it has posted.
    @MainActor
    final class Setup {
        let client: MockClient
        let factory: MockClientFactory
        let model: GMAppModel
        let store: AuthDataStore
        private(set) var notifications: [GMMessageNotification] = []

        init() throws {
            let client = MockClient(isLoggedIn: true)
            for key in [
                GMAppModel.lastSelectedConversationKey, GMPreferences.notificationWatermark,
                GMPreferences.inboxCompletedAt, GMPreferences.contactsRefreshedAt, GMPreferences.inboxScan,
                GMPreferences.backgroundSyncHistory, GMPreferences.backgroundRefreshEnabled,
                GMPreferences.notificationsWhenActive, GMPreferences.sendReadReceipts,
                GMPreferences.pushConfigurationJSON,
            ] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            self.client = client
            factory = MockClientFactory(loadedClient: client)
            store = try makeTempStore()
            // Lets the model know there's a session, and so a cache worth reading.
            try Data("{}".utf8).write(to: store.directory.appendingPathComponent("auth_data.json"))
            var post: (GMMessageNotification) -> Void = { _ in }
            model = GMAppModel(store: store, clientFactory: factory) { post($0) }
            post = { [weak self] in self?.notifications.append($0) }
        }

        deinit {
            try? FileManager.default.removeItem(at: store.directory)
        }
    }

    // MARK: - Starting and connecting

    @Test
    func startingTwiceConnectsOnce() async throws {
        let setup = try Setup()
        async let first: Void = setup.model.start()
        async let second: Void = setup.model.start()
        _ = await (first, second)
        #expect(setup.client.connectCalls == 1)
        #expect(setup.model.screen == .ready)
        #expect(setup.model.connectionStatusText == "Connected")
    }

    @Test
    func failedConnectionIsRetriedWithoutAnAlert() async throws {
        let setup = try Setup()
        setup.client.onConnect = { throw URLError(.notConnectedToInternet) }
        await setup.model.start()
        #expect(setup.model.screen == .ready)
        #expect(setup.model.errorMessage == nil)
        #expect(setup.model.connectionStatusText == "Reconnecting...")

        setup.client.onConnect = {}
        await waitUntil { setup.model.connectionStatusText == "Connected" }
        #expect(setup.client.reconnectCalls == 1)
    }

    @Test
    func onlyARejectedLoginEndsTheSession() async throws {
        let setup = try Setup()
        await setup.model.start()
        setup.client.onList = { _, _ in throw GMHTTPError.httpError(statusCode: 403, body: nil) }
        await setup.model.refreshConversations()
        #expect(setup.model.screen == .ready)

        setup.client.onList = { _, _ in throw GMClientError.pairingRejected }
        await setup.model.refreshConversations()
        #expect(setup.model.screen == .ready)
        #expect(setup.model.errorMessage?.contains("pair again") == true)

        setup.client.onList = { _, _ in throw GMClientError.loginRejected }
        await setup.model.refreshConversations()
        #expect(setup.model.screen == .needsPairing)
        #expect(!setup.store.exists)
    }

    @Test
    func leavingTheAppDisconnectsAndReturningReconnects() async throws {
        let setup = try Setup()
        await setup.model.handleScenePhaseChange(.active)
        #expect(setup.client.connectCalls == 1)

        // Control Center or an alert.
        await setup.model.handleScenePhaseChange(.inactive)
        await setup.model.handleScenePhaseChange(.active)
        #expect(setup.client.disconnectCalls == 0)
        #expect(setup.client.reconnectCalls == 0)

        await setup.model.handleScenePhaseChange(.background)
        #expect(setup.client.disconnectCalls == 1)
        await setup.model.handle(.listenFatalError(URLError(.networkConnectionLost)))
        await setup.model.handleScenePhaseChange(.active)
        #expect(setup.client.reconnectCalls == 1)
        #expect(setup.model.connectionStatusText == "Connected")
        #expect(setup.model.errorMessage == nil)
    }

    @Test
    func logoutErasesEverythingBeforeThePhoneAnswers() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 10)]) }
        await setup.model.start()
        setup.model.setDraft("secret", for: "a")
        let gate = Gate()
        setup.client.onUnpair = { await gate.wait() }

        let logout = Task { await setup.model.logout() }
        await waitUntil { gate.hasWaiters }
        #expect(setup.model.screen == .needsPairing)
        #expect(setup.model.conversations.isEmpty)
        #expect(setup.model.draft(for: "a").isEmpty)
        #expect(!setup.store.exists)
        // Anything that was waiting to be written must not come back.
        try await Task.sleep(nanoseconds: 700_000_000)
        let cache = setup.store.directory.appendingPathComponent("Cache/conversations.pb")
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        gate.open()
        await logout.value
    }

    // MARK: - Conversations

    @Test
    func refreshingNeverChangesTheOpenConversation() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20), makeConversation("b", at: 10)]) }
        await setup.model.start()
        #expect(setup.model.selectedConversationID == nil)

        await setup.model.selectConversation("b")
        setup.client.onList = { _, _ in makePage([makeConversation("c", at: 30), makeConversation("a", at: 20)]) }
        await setup.model.refreshConversations()
        #expect(setup.model.selectedConversationID == "b")
        #expect(setup.model.conversations.map(\.conversationID) == ["c", "a", "b"])
    }

    @Test
    func newestPageDropsConversationsThatLeftTheFolder() {
        let existing = [30, 20, 10, 5].map { makeConversation("\($0)", at: $0) }
        let page = [makeConversation("30", at: 30), makeConversation("10", at: 10)]
        let partial = GMAppModel.mergeNewestPage(existing: existing, page: page, isWholeFolder: false, keeping: nil)
        #expect(partial.map(\.conversationID) == ["30", "10", "5"])
        let whole = GMAppModel.mergeNewestPage(existing: existing, page: page, isWholeFolder: true, keeping: nil)
        #expect(whole.map(\.conversationID) == ["30", "10"])
    }

    @Test
    func switchingFoldersDiscardsTheSlowAnswerForTheOldOne() async throws {
        let setup = try Setup()
        await setup.model.start()
        let gate = Gate()
        setup.client.onList = { folder, _ in
            if folder == .inbox {
                await gate.wait()
                return makePage([makeConversation("inbox", at: 10)])
            }
            return makePage([makeConversation("archived", at: 5, status: .archived)])
        }
        let refresh = Task { await setup.model.refreshConversations() }
        await waitUntil { gate.hasWaiters }
        await setup.model.selectConversationFolder(.archive)
        #expect(setup.model.conversations.map(\.conversationID) == ["archived"])
        gate.open()
        await refresh.value
        #expect(setup.model.conversations.map(\.conversationID) == ["archived"])

        // An inbox conversation changing doesn't put it in the archive.
        await setup.model.handle(.conversation(makeConversation("inbox", at: 40)))
        #expect(setup.model.conversations.map(\.conversationID) == ["archived"])
    }

    @Test
    func archivingOnThePhoneRemovesTheConversation() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20)]) }
        await setup.model.start()
        await setup.model.handle(.conversation(makeConversation("a", at: 20, status: .archived)))
        #expect(setup.model.conversations.isEmpty)
    }

    // MARK: - Messages

    @Test
    func slowMessagesDontShowInAnotherConversation() async throws {
        let setup = try Setup()
        await setup.model.start()
        let gate = Gate()
        setup.client.onFetch = { conversationID, _ in
            if conversationID == "a" { await gate.wait() }
            return ([makeMessage("\(conversationID)1", in: conversationID, at: 1)], nil)
        }
        let slow = Task { await setup.model.selectConversation("a") }
        await waitUntil { gate.hasWaiters }
        await setup.model.selectConversation("b")
        gate.open()
        await slow.value
        #expect(setup.model.messages.map(\.messageID) == ["b1"])
        #expect(!setup.model.isLoadingMessages)
    }

    @Test
    func savedMessagesShowFirstAndNewOnesAreAlwaysFetched() async throws {
        let setup = try Setup()
        await setup.model.start()
        setup.client.onFetch = { id, _ in ([makeMessage("1", in: id, at: 1)], nil) }
        await setup.model.selectConversation("a")
        await setup.model.selectConversation(nil)

        let gate = Gate()
        setup.client.onFetch = { id, _ in
            await gate.wait()
            return ([makeMessage("1", in: id, at: 1), makeMessage("2", in: id, at: 2)], nil)
        }
        let open = Task { await setup.model.selectConversation("a") }
        await waitUntil { gate.hasWaiters }
        #expect(setup.model.messages.map(\.messageID) == ["1"])
        // A refresh keeps showing them too.
        gate.open()
        await open.value
        #expect(setup.model.messages.map(\.messageID) == ["1", "2"])
    }

    @Test
    func sentMessageIsShownOnceEvenWithoutItsTemporaryID() {
        let status = Conversations_MessageStatusType.outgoingComplete
        let waiting = makeMessage("tmp_1", in: "a", at: 100, text: "ok", status: .outgoingSending, tmpID: "tmp_1")
        let sent = makeMessage("tmp_1", in: "a", at: 100, text: "ok", status: status, tmpID: "tmp_1")
        let real = makeMessage("7", in: "a", at: 101, text: "ok", status: status)
        let other = makeMessage("8", in: "a", at: 102, text: "ok", status: .incomingComplete)

        for placeholder in [waiting, sent] {
            let merged = GMAppModel.mergeReportedMessage(existing: [placeholder], message: real)
            #expect(merged.map(\.messageID) == ["7"])
            #expect(GMAppModel.mergeReportedMessage(existing: [placeholder], message: other).count == 2)
        }
        // A second one with the same text is still on its way, and mustn't disappear.
        let second = makeMessage("tmp_2", in: "a", at: 103, text: "ok", status: .outgoingSending, tmpID: "tmp_2")
        #expect(GMAppModel.mergeReportedMessage(existing: [real, second], message: real).count == 2)
        #expect(GMAppModel.mergeNewestPage(
            existing: [real, second], cursor: nil, page: [real], pageCursor: nil
        ).messages.count == 2)
        // A double that an earlier version saved goes away with the next refresh.
        #expect(GMAppModel.mergeNewestPage(
            existing: [sent, real], cursor: nil, page: [real], pageCursor: nil
        ).messages.map(\.messageID) == ["7"])
    }

    @Test
    func noticesAreNotMessagesFromMe() {
        var notice = makeMessage("1", in: "a", at: 1, status: .tombstoneOneOnOneSmsCreated)
        notice.senderParticipant.isMe = true
        #expect(notice.messageStatus.status.isNotice)
        #expect(!notice.isFromMe)
        #expect(!Conversations_MessageStatusType.outgoingComplete.isNotice)
        #expect(!Conversations_MessageStatusType.messageDeleted.isNotice)
    }

    @Test
    func contactsThatStartWithTheTextComeFirst() {
        let contacts = ["Alex Schomer", "Sam Holt", "Hope Diaz", "Zoë Hart"].map { name in
            var contact = Conversations_Contact()
            contact.name = name
            contact.number.number = "+12025550123"
            return contact
        }
        func names(_ query: String) -> [String] {
            GMAppModel.contacts(matching: query, in: contacts, limit: 20).map(\.name)
        }
        #expect(names("ho") == ["Hope Diaz", "Sam Holt", "Alex Schomer"])
        #expect(names("zoe") == ["Zoë Hart"])
        #expect(names("5550").count == 4)
        #expect(names("x9").isEmpty)
    }

    @Test
    func initialsSkipNumbersAndPunctuation() {
        #expect(GMAppModel.initials(for: "Maya (Work) Chen") == "MC")
        #expect(GMAppModel.initials(for: "Mom") == "M")
        #expect(GMAppModel.initials(for: "(202) 555-0123") == nil)
        #expect(GMAppModel.initials(for: "") == nil)
    }

    @Test
    func newestMessagesReplaceAnOldCacheTheyDontReach() {
        let old = [makeMessage("1", in: "a", at: 1), makeMessage("2", in: "a", at: 2)]
        let page = [makeMessage("8", in: "a", at: 8), makeMessage("9", in: "a", at: 9)]
        let gap = GMAppModel.mergeNewestPage(existing: old, cursor: makeCursor("old"), page: page, pageCursor: makeCursor("new"))
        #expect(gap.messages.map(\.messageID) == ["8", "9"])
        #expect(gap.cursor?.lastItemID == "new")

        // 3 was deleted on the phone; 1 is older than the page, so it says nothing about 1.
        let existing = [1, 2, 3, 4].map { makeMessage("\($0)", in: "a", at: $0) }
        let overlapping = [makeMessage("2", in: "a", at: 2), makeMessage("4", in: "a", at: 4)]
        let merged = GMAppModel.mergeNewestPage(
            existing: existing, cursor: makeCursor("old"), page: overlapping, pageCursor: makeCursor("new")
        )
        #expect(merged.messages.map(\.messageID) == ["1", "2", "4"])
        #expect(merged.cursor?.lastItemID == "old")
    }

    @Test
    func failingToLoadOlderMessagesKeepsThePlace() async throws {
        let setup = try Setup()
        await setup.model.start()
        setup.client.onFetch = { id, cursor in
            if cursor == nil { return ([makeMessage("2", in: id, at: 2)], makeCursor("2")) }
            throw URLError(.timedOut)
        }
        await setup.model.selectConversation("a")
        await setup.model.syncAllMessagesForSelected()
        #expect(setup.model.hasOlderMessages)
        #expect(setup.model.errorMessage != nil)

        setup.client.onFetch = { id, cursor in
            if cursor == nil { return ([makeMessage("2", in: id, at: 2)], makeCursor("2")) }
            return ([makeMessage("1", in: id, at: 1)], nil)
        }
        await setup.model.syncAllMessagesForSelected()
        #expect(setup.model.messages.map(\.messageID) == ["1", "2"])
        #expect(!setup.model.hasOlderMessages)
    }

    @Test
    func messagesAreOnlyMarkedReadWhileTheAppIsInFront() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 1)]) }
        setup.client.onFetch = { id, _ in ([makeMessage("1", in: id, at: 1)], nil) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        await setup.model.handle(.message(makeMessage("2", in: "a", at: 2), isOld: false))
        try await Task.sleep(nanoseconds: 1_100_000_000)
        #expect(setup.client.readMessageIDs.isEmpty)
        #expect(setup.model.conversations.first?.unread == true)

        await setup.model.handleScenePhaseChange(.active)
        await waitUntil { !setup.client.readMessageIDs.isEmpty }
        #expect(setup.client.readMessageIDs == ["2"])
        #expect(setup.model.conversations.first?.unread == false)
    }

    @Test
    func deletingReportsARefusalAndHandlesUnsentMessages() async throws {
        let setup = try Setup()
        setup.client.onFetch = { id, _ in ([makeMessage("1", in: id, at: 1)], nil) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        setup.client.acceptsDeletes = false
        await setup.model.deleteMessage(messageID: "1")
        #expect(setup.model.messages.count == 1)
        #expect(setup.model.errorMessage != nil)

        setup.client.onSend = { _ in throw URLError(.notConnectedToInternet) }
        await setup.model.sendMessage(text: "never sent", to: "a")
        let unsent = try #require(setup.model.messages.last)
        await setup.model.deleteMessage(messageID: unsent.messageID)
        #expect(setup.model.messages.map(\.messageID) == ["1"])
        #expect(setup.client.deletedMessageIDs == ["1"])
    }

    // MARK: - Sending

    @Test
    func aMessageGoesToTheConversationItWasWrittenIn() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20), makeConversation("b", at: 10)]) }
        setup.client.onFetch = { id, _ in ([makeMessage("\(id)1", in: id, at: 1)], nil) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        let gate = Gate()
        setup.client.onSend = { _ in
            await gate.wait()
            return .success
        }
        let send = Task { await setup.model.sendMessage(text: "for a", to: "a") }
        await waitUntil { gate.hasWaiters }
        await setup.model.selectConversation("b")
        gate.open()
        await send.value

        #expect(setup.client.sentRequests.map(\.conversationID) == ["a"])
        #expect(setup.model.messages.map(\.messageID) == ["b1"])
        await setup.model.selectConversation("a")
        let sent = try #require(setup.model.messages.last)
        #expect(sent.plainText == "for a")
        #expect(sent.messageStatus.status == .outgoingComplete)
    }

    @Test
    func messagesAreSentInTheOrderTheyWereWritten() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20)]) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        let gate = Gate()
        setup.client.onSend = { _ in
            await gate.wait()
            return .success
        }
        let first = Task { await setup.model.sendMessage(text: "one", to: "a") }
        await waitUntil { gate.hasWaiters }
        let second = Task { await setup.model.sendMessage(text: "two", to: "a") }
        await waitUntil { setup.model.messages.count == 2 }
        #expect(setup.client.sentRequests.count == 1)
        #expect(setup.model.messages.map(\.plainText) == ["one", "two"])
        gate.open()
        await first.value
        await second.value
        #expect(setup.client.sentRequests.map { $0.messagePayload.messageInfo[0].messageContent.content } == ["one", "two"])
    }

    @Test
    func noAnswerIsNotShownAsNotSent() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20)]) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        setup.client.onSend = { _ in throw URLError(.timedOut) }
        await setup.model.sendMessage(text: "maybe", to: "a")
        let unconfirmed = try #require(setup.model.messages.last)
        #expect(unconfirmed.messageStatus.statusText == GMAppModel.unconfirmedText)
        #expect(setup.model.errorMessage == nil)

        // The phone did get it, which the next refresh shows.
        setup.client.onFetch = { id, _ in
            let time = unconfirmed.timestamp / 1_000_000 + 2
            return ([makeMessage("real", in: id, at: time, text: "maybe", status: .outgoingDelivered)], nil)
        }
        await setup.model.refreshOpenConversation()
        #expect(setup.model.messages.map(\.messageID) == ["real"])
    }

    @Test
    func aFailedMessageCanBeSentAgain() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20)]) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        setup.client.onSend = { _ in .failure4 }
        let photo = GMOutgoingAttachment(data: Data([1, 2, 3]), fileName: "p.jpg", mimeType: "image/jpeg")
        await setup.model.sendMedia(photo, caption: "look", to: "a")
        let failed = try #require(setup.model.messages.last)
        #expect(failed.messageStatus.status.isOutgoingFailure)
        #expect(failed.messageStatus.statusText.hasPrefix("Not sent"))

        setup.client.onSend = { _ in .success }
        await setup.model.retryMessage(failed)
        #expect(setup.model.messages.count == 1)
        #expect(setup.model.messages.last?.messageStatus.status == .outgoingComplete)
        let request = try #require(setup.client.sentRequests.last)
        #expect(request.tmpID != failed.tmpID)
        #expect(request.messagePayload.messageInfo.first?.mediaContent.mediaID == "uploaded")
    }

    @Test
    func theRealMessageReplacesTheTemporaryOne() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20)]) }
        await setup.model.start()
        await setup.model.selectConversation("a")
        let gate = Gate()
        setup.client.onSend = { request in
            // The message can come back before the answer to the request does.
            let real = makeMessage("real", in: "a", at: 30, status: .outgoingDelivered, tmpID: request.tmpID)
            await setup.model.handle(.message(real, isOld: false))
            gate.open()
            throw URLError(.networkConnectionLost)
        }
        await setup.model.sendMessage(text: "hi", to: "a")
        await gate.wait()
        #expect(setup.model.messages.map(\.messageID) == ["real"])
        #expect(setup.model.messages.first?.messageStatus.status == .outgoingDelivered)
    }

    @Test
    func newConversationChecksTheNumberAndUsesTheChosenSIM() async throws {
        #expect(GMPhoneNumber.sendable("Alice") == nil)
        #expect(GMPhoneNumber.sendable("12") == nil)
        #expect(GMPhoneNumber.sendable("call 555 0100") == nil)
        #expect(GMPhoneNumber.sendable("(415) 555-0100") == "+14155550100")
        #expect(GMPhoneNumber.sendable("+44 20 7946 0000") == "+442079460000")
        #expect(GMPhoneNumber.sendable("72975") == "72975")

        let setup = try Setup()
        await setup.model.start()
        await setup.model.handle(.settings(twoSIMSettings()))
        await #expect(throws: GMSendError.invalidNumber) {
            try await setup.model.createConversation(phoneNumberRaw: "Alice", initialMessage: "hi", simID: nil)
        }
        #expect(setup.client.createdNumbers.isEmpty)

        try await setup.model.createConversation(phoneNumberRaw: "415 555 0100", initialMessage: "hi", simID: "sim2")
        await waitUntil { !setup.client.sentRequests.isEmpty }
        let request = try #require(setup.client.sentRequests.first)
        #expect(setup.client.createdNumbers == [["+14155550100"]])
        #expect(request.conversationID == "new")
        #expect(request.messagePayload.participantID == "sim2")
        #expect(request.simpayload.simnumber == 2)
        #expect(setup.model.selectedConversationID == "new")
    }

    @Test
    func aSIMChoiceLastsUntilThePhoneChangesItsOwn() async throws {
        let setup = try Setup()
        var conversation = makeConversation("a", at: 20)
        conversation.defaultOutgoingID = "me"
        setup.client.onList = { _, _ in makePage([conversation]) }
        await setup.model.start()
        await setup.model.handle(.settings(twoSIMSettings()))
        // Updates that leave the SIMs out don't remove them.
        await setup.model.handle(.settings(Settings_Settings()))
        #expect(setup.model.sims.map(\.id) == ["me", "sim2"])
        #expect(setup.model.outgoingSIM(forConversation: "a")?.id == "me")

        setup.model.chooseSIM("sim2", forConversation: "a")
        #expect(setup.model.outgoingSIM(forConversation: "a")?.id == "sim2")
        conversation.defaultOutgoingID = "sim2"
        await setup.model.handle(.conversation(conversation))
        conversation.defaultOutgoingID = "me"
        await setup.model.handle(.conversation(conversation))
        #expect(setup.model.outgoingSIM(forConversation: "a")?.id == "sim2")
    }

    private func twoSIMSettings() -> Settings_Settings {
        var settings = Settings_Settings()
        for (index, id) in ["me", "sim2"].enumerated() {
            var card = Settings_SIMCard()
            card.simparticipant.id = id
            card.simdata.simpayload.simnumber = Int32(index + 1)
            card.simdata.carrierName = "Carrier \(index + 1)"
            settings.simcards.append(card)
        }
        return settings
    }

    // MARK: - Notifications and background refresh

    @Test
    func notificationsAreOnlyForNewMessagesTheUserIsntLookingAt() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in
            makePage([makeConversation("a", at: 20), makeConversation("b", at: 10), makeConversation("s", at: 5, status: .spamFolder)])
        }
        await setup.model.start()
        await setup.model.selectConversation("a")
        await setup.model.handle(.message(makeMessage("sent", in: "b", at: 21, status: .outgoingDelivered), isOld: false))
        await setup.model.handle(.message(makeMessage("notice", in: "b", at: 21, status: .tombstoneParticipantJoined), isOld: false))
        await setup.model.handle(.message(makeMessage("old", in: "b", at: 22), isOld: true))
        await setup.model.handle(.message(makeMessage("spam", in: "s", at: 23), isOld: false))
        #expect(setup.notifications.isEmpty)
        await setup.model.handle(.message(makeMessage("new", in: "b", at: 24), isOld: false))
        await setup.model.handle(.message(makeMessage("new", in: "b", at: 24), isOld: false))
        #expect(setup.notifications.map(\.messageID) == ["new"])

        await setup.model.handleScenePhaseChange(.active)
        await setup.model.handle(.message(makeMessage("open", in: "a", at: 25), isOld: false))
        await setup.model.handle(.message(makeMessage("other", in: "b", at: 26), isOld: false))
        #expect(setup.notifications.count == 1)
        UserDefaults.standard.set(true, forKey: GMPreferences.notificationsWhenActive)
        await setup.model.handle(.message(makeMessage("open2", in: "a", at: 27), isOld: false))
        await setup.model.handle(.message(makeMessage("other2", in: "b", at: 28), isOld: false))
        #expect(setup.notifications.map(\.messageID) == ["new", "other2"])
    }

    @Test
    func backgroundRefreshNotifiesAboutWhatIsNewAndUnread() async throws {
        let setup = try Setup()
        setup.client.onList = { _, _ in makePage([makeConversation("a", at: 20, unread: true)]) }

        // The first look only records what's there.
        #expect(await setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.notifications.isEmpty)
        #expect(setup.client.connectCalls == 0)

        setup.client.onList = { _, _ in
            makePage([
                makeConversation("b", at: 40, unread: true), makeConversation("c", at: 35),
                makeConversation("a", at: 20, unread: true),
            ])
        }
        setup.client.onConnectBackground = {
            await setup.model.eventHandler.handleEvent(.message(makeMessage("b1", in: "b", at: 30), isOld: true))
            await setup.model.eventHandler.handleEvent(.message(makeMessage("c1", in: "c", at: 35), isOld: true))
        }
        #expect(await setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.notifications.map(\.messageID) == ["b1", "b-last"])
        #expect(setup.notifications.last?.title == "Name b")
        #expect(setup.model.backgroundSyncHistory.first?.notificationCount == 2)
        #expect(setup.model.backgroundSyncHistory.first?.problem == nil)

        setup.client.onConnectBackground = {}
        #expect(await setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.notifications.count == 2)

        // Opening the app afterwards connects as usual.
        await setup.model.handleScenePhaseChange(.active)
        #expect(setup.model.screen == .ready)
        #expect(setup.client.connectCalls == 1)
    }

    @Test
    func backgroundRefreshStillNotifiesWhenThePhoneDoesntAnswer() async throws {
        let setup = try Setup()
        UserDefaults.standard.set(10_000_000, forKey: GMPreferences.notificationWatermark)
        setup.client.onList = { _, _ in throw URLError(.timedOut) }
        setup.client.onConnectBackground = {
            await setup.model.eventHandler.handleEvent(.message(makeMessage("b1", in: "b", at: 30), isOld: true))
        }
        #expect(await !setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.notifications.map(\.messageID) == ["b1"])
    }

    @Test
    func backgroundProblemsWaitUntilTheAppIsOpened() async throws {
        let setup = try Setup()
        // Before the first unlock after a restart, the saved session can't be read.
        setup.factory.loadError = CocoaError(.fileReadNoPermission)
        #expect(await !setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.model.screen == .loading)

        setup.factory.loadError = nil
        setup.client.onConnectBackground = { throw GMClientError.loginRejected }
        #expect(await !setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.store.exists)
        await setup.model.handleScenePhaseChange(.active)
        #expect(setup.model.screen == .needsPairing)
        #expect(setup.model.errorMessage != nil)
    }

    @Test
    func openingTheAppStopsABackgroundRefresh() async throws {
        let setup = try Setup()
        setup.client.onConnectBackground = { try await Task.sleep(nanoseconds: 60_000_000_000) }
        let refresh = Task { await setup.model.performBackgroundRefresh(trigger: .refresh) }
        await waitUntil { setup.client.connectBackgroundCalls == 1 }
        await setup.model.handleScenePhaseChange(.active)
        #expect(await !refresh.value)
        #expect(setup.model.connectionStatusText == "Connected")
    }

    @Test
    func backgroundRefreshCanBeTurnedOff() async throws {
        let setup = try Setup()
        UserDefaults.standard.set(false, forKey: GMPreferences.backgroundRefreshEnabled)
        #expect(await setup.model.performBackgroundRefresh(trigger: .refresh))
        #expect(setup.client.connectBackgroundCalls == 0)
        UserDefaults.standard.removeObject(forKey: GMPreferences.backgroundRefreshEnabled)
    }

    // MARK: - Fetching the whole list

    /// A phone with this many conversations, "c0" being the newest. Pages have 25.
    private func servePages(_ client: MockClient, count: Int, newestAt: Int64 = 1000, asked: @escaping (Int) -> Void) {
        let all = (0..<count).map { makeConversation("c\($0)", at: newestAt - Int64($0)) }
        client.onList = { _, cursor in
            let start = cursor.flatMap { Int($0.lastItemID) } ?? 0
            asked(start)
            let end = min(start + 25, all.count)
            return makePage(Array(all[start..<end]), cursor: end < all.count ? String(end) : nil)
        }
    }

    @Test
    func olderConversationsAreFetchedOnceADay() async throws {
        let setup = try Setup()
        var asked: [Int] = []
        servePages(setup.client, count: 60) { asked.append($0) }
        await setup.model.start()
        #expect(setup.model.conversations.count == 25)
        await waitUntil { setup.model.folderCompletedAt[.inbox] != nil }
        #expect(asked == [0, 25, 50])
        #expect(setup.model.conversations.count == 60)
        #expect(UserDefaults.standard.object(forKey: GMPreferences.inboxCompletedAt) != nil)

        asked = []
        await setup.model.refreshConversations()
        #expect(asked == [0])
        #expect(setup.model.loadMoreConversationsTask == nil)

        setup.model.folderCompletedAt[.inbox] = Date(timeIntervalSinceNow: -25 * 3600)
        await setup.model.refreshConversations()
        #expect(setup.model.loadMoreConversationsTask != nil)
    }

    @Test
    func aGapInTheListIsFilled() async throws {
        let setup = try Setup()
        servePages(setup.client, count: 60) { _ in }
        await setup.model.start()
        await waitUntil { setup.model.folderCompletedAt[.inbox] != nil }

        // Every conversation has had a new message, and the oldest ones are gone.
        servePages(setup.client, count: 40, newestAt: 5000) { _ in }
        await setup.model.refreshConversations()
        #expect(setup.model.folderCompletedAt[.inbox] == nil)
        #expect(UserDefaults.standard.object(forKey: GMPreferences.inboxCompletedAt) == nil)
        await waitUntil { setup.model.folderCompletedAt[.inbox] != nil }
        #expect(setup.model.conversations.count == 40)
        let oldNewest = makeConversation("x", at: 1000).lastMessageTimestamp
        #expect(setup.model.conversations.allSatisfy { $0.lastMessageTimestamp > oldNewest })
    }

    @Test
    func fetchingOlderConversationsGoesOnWhereItStopped() async throws {
        let setup = try Setup()
        var asked: [Int] = []
        servePages(setup.client, count: 80) { asked.append($0) }
        let serve = setup.client.onList
        // The connection closes during the third page, as it does when the user leaves the app.
        setup.client.onList = { folder, cursor in
            if cursor?.lastItemID == "50" { throw URLError(.networkConnectionLost) }
            return try await serve(folder, cursor)
        }
        // This one isn't on the phone any more.
        setup.model.conversations = [makeConversation("gone", at: 10)]
        await setup.model.start()
        await waitUntil { setup.model.folderScans[.inbox]?.found.count == 50 }
        await waitUntil { setup.model.loadMoreConversationsTask == nil }
        #expect(setup.model.folderCompletedAt[.inbox] == nil)
        // It's also there after the app has been closed.
        #expect(GMFolderScan.load() == setup.model.folderScans[.inbox])

        asked = []
        setup.client.onList = serve
        await setup.model.refreshConversations()
        // One that comes back meanwhile, for example from the archive, stays.
        setup.model.handleConversationUpdate(makeConversation("back", at: 20))
        await waitUntil { setup.model.folderCompletedAt[.inbox] != nil }
        #expect(asked == [0, 50, 75])
        #expect(setup.model.conversations.count == 81)
        #expect(setup.model.conversations.contains { $0.conversationID == "back" })
        #expect(GMFolderScan.load() == nil)
    }

    // MARK: - Choosing a phone

    @Test
    func pairingAsksWhichPhoneIfThereAreSeveral() async throws {
        let client = MockClient(isLoggedIn: false)
        client.googlePairingPhones = [
            GMPairablePhone(id: "new", lastActive: Date()), GMPairablePhone(id: "old", lastActive: nil),
        ]
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let model = GMAppModel(store: store, clientFactory: MockClientFactory(loadedClient: client))
        let credentials = GooglePairingCredentials(cookies: ["SID": "x"], botGuard: nil)

        model.startGooglePairing(credentials: credentials)
        await waitUntil { !model.pairingPhones.isEmpty }
        #expect(model.pairingPhones.map(\.id) == ["new", "old"])
        #expect(model.pairingEmoji == nil)
        await model.cancelPairing()
        await waitUntil { model.pairingPhones.isEmpty }
        #expect(client.googlePairingChosenPhoneID == nil)
        #expect(model.errorMessage == nil)
        #expect(model.screen == .needsPairing)

        model.startGooglePairing(credentials: credentials)
        await waitUntil { !model.pairingPhones.isEmpty }
        model.choosePairingPhone("old")
        await waitUntil { model.pairingEmoji != nil }
        #expect(client.googlePairingChosenPhoneID == "old")
        #expect(model.pairingPhones.isEmpty)
        await model.cancelPairing()
    }

    // MARK: - Log

    @Test
    func logSurvivesARestartAndCanBeExported() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GMLog-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let earlier = "earlier-\(UUID().uuidString)"
        try Data("[1.000] [app] INFO: \(earlier)\n".utf8).write(to: url)
        GMLog.keepOnDisk(at: url)
        let later = "later-\(UUID().uuidString)"
        GMLog.info(.app, later)
        GMLog.saveNow()
        let saved = try String(contentsOf: url, encoding: .utf8)
        #expect(saved.contains(earlier))
        #expect(saved.contains(later))

        let setup = try Setup()
        let report = setup.model.logReport()
        #expect(report.hasPrefix("SwiftGMessages log\n"))
        #expect(report.contains(earlier))
        #expect(report.contains(later))
        let short = setup.model.logReport(lineLimit: 1)
        #expect(short.contains("Showing the last 1 of"))
        #expect(!short.contains(earlier))
    }

    // MARK: - Cache

    @Test
    func cacheWritesEverythingWhenAskedAndStaysWithinItsSize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GMCache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = GMCacheStore(rootURL: root, mediaLimitBytes: 1000)
        await cache.saveConversations([makeConversation("a", at: 1)])
        await cache.saveMessages(conversationID: "a", messages: [makeMessage("1", in: "a", at: 1)], cursor: nil)
        await cache.flushAll()
        let reopened = GMCacheStore(rootURL: root)
        #expect(await reopened.loadConversations()?.count == 1)
        #expect(await reopened.loadMessages(conversationID: "a")?.messages.count == 1)

        for index in 0..<5 {
            _ = await cache.storeMedia(
                data: Data(count: 400), mediaID: "m\(index)", mimeType: "image/png", suggestedName: nil
            )
        }
        #expect(await cache.cachedMediaURL(mediaID: "m4") != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("media").path)
        #expect(files.count <= 2)
    }
}
