import CloudKit
import StoreKit
import SwiftData
import SwiftUI
import UserNotifications

enum ShareCalTab {
    case calendar
    case activity
    case invites
    case settings
}

enum SettingsFocusTarget: Hashable {
    case calendarAccess
    case pairing
    /// Scroll to the pairing card and open the invite sheet to send my link back.
    case shareBack
}

enum RootSheet: Identifiable, Equatable {
    case initialProfilePrompt
    case existingICloudDataRecovery
    case partnerNotePrompt
    case pairingSafetyNotice
    case shareBackPrompt

    var id: String {
        switch self {
        case .initialProfilePrompt:
            return "initialProfilePrompt"
        case .existingICloudDataRecovery:
            return "existingICloudDataRecovery"
        case .partnerNotePrompt:
            return "partnerNotePrompt"
        case .pairingSafetyNotice:
            return "pairingSafetyNotice"
        case .shareBackPrompt:
            return "shareBackPrompt"
        }
    }
}

struct RootView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SettingsStore.self) private var settings
    @Environment(AppServices.self) private var services
    @Environment(\.requestReview) private var requestReview
    @State private var isRunningForegroundSync = false
    @State private var selectedTab: ShareCalTab = .calendar
    @State private var calendarFocusRequest: CalendarFocusRequest?
    @State private var settingsFocus: SettingsFocusTarget?
    @State private var activeRootSheet: RootSheet?
    @State private var hasEvaluatedExistingICloudDataPrompt = false
    @State private var hasLookedUpCloudProfile = false
    @State private var isLookingUpCloudProfile = false
    @State private var pendingReplacementOwnerID: String?
    @State private var showPairingConflictAlert = false
    @Query(sort: \EventInvitation.startDate) private var invitations: [EventInvitation]
    @Query(sort: \CalendarAccessRequest.createdAt) private var accessRequests: [CalendarAccessRequest]
    @Query(sort: \EventComment.createdAt) private var comments: [EventComment]
    @Query(sort: \EventMirror.startDate) private var mirrors: [EventMirror]

    private var pairingStatus: PairingStatus {
        PairingSettingsPolicy.status(
            hasStartedPairing: settings.hasStartedPairing,
            outgoingParticipantIDs: settings.outgoingShareParticipantIDs,
            incomingOwnerID: settings.displayedIncomingOwnerID
        )
    }

    private var pendingInviteBadgeCount: Int {
        PendingActionBadgePolicy.count(
            invitations: invitations,
            accessRequests: accessRequests,
            currentMemberID: settings.currentMemberID
        )
    }

    private var unreadActivityCount: Int {
        ActivityFeedPolicy.unreadCount(
            comments: comments,
            mirrors: mirrors,
            invitations: invitations,
            currentMemberID: settings.currentMemberID,
            lastSeenActivityAt: settings.lastSeenActivityAt
        )
    }

    /// Keep the springboard icon badge in sync with the in-app unread/pending counts.
    /// Nothing else writes the icon badge after the silent-push migration, so this both
    /// clears a badge orphaned by an older visible push and makes the badge self-clearing.
    private func syncAppIconBadge() {
        let count = AppIconBadgePolicy.badgeCount(
            unreadActivityCount: unreadActivityCount,
            pendingInviteCount: pendingInviteBadgeCount
        )
        UNUserNotificationCenter.current().setBadgeCount(count)
    }

    // The rating-prompt triggers sit outside `rootContent`: that modifier chain is
    // already at the limit of what the type-checker solves in reasonable time.
    var body: some View {
        rootContent
            .directDistributionUpdatePrompt(strings: settings.strings)
            .task { await requestReviewAtHappyMomentIfNeeded() }
            .onChange(of: comments.count) { _, _ in
                Task { await requestReviewAtHappyMomentIfNeeded() }
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else { return }
                Task { await requestReviewAtHappyMomentIfNeeded() }
            }
            .onChange(of: activeRootSheet) { _, newSheet in
                guard newSheet == nil else { return }
                Task { await requestReviewAtHappyMomentIfNeeded() }
            }
    }

    private var rootContent: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                CalendarTabView(
                    focusRequest: $calendarFocusRequest,
                    onOpenSettings: { focus in
                        settingsFocus = focus
                        selectedTab = .settings
                    }
                )
            }
            .tabItem {
                Label(settings.strings.calendarTab, systemImage: "calendar")
            }
            .tag(ShareCalTab.calendar)

            NavigationStack {
                ActivityTabView()
            }
            .tabItem {
                Label(settings.strings.activityTab, systemImage: "bubble.left.and.bubble.right")
            }
            .badge(unreadActivityCount)
            .tag(ShareCalTab.activity)

            NavigationStack {
                InvitesTabView { invitation in
                    guard let request = CalendarFocusPolicy.request(for: invitation) else { return }
                    calendarFocusRequest = request
                    selectedTab = .calendar
                }
            }
            .tabItem {
                Label(settings.strings.invitesTab, systemImage: "envelope")
            }
            .badge(pendingInviteBadgeCount)
            .tag(ShareCalTab.invites)

            NavigationStack {
                SettingsTabView(focus: $settingsFocus)
            }
            .tabItem {
                Label(settings.strings.usTab, systemImage: "person.2")
            }
            .tag(ShareCalTab.settings)
        }
        .tint(OurDaysTheme.ink)
        .task {
            await Task.yield()
            await reevaluateRootSheetFlow()
        }
        .task {
            // Clear any badge orphaned by a pre-silent-push build and seed the live count.
            syncAppIconBadge()
        }
        .onChange(of: unreadActivityCount) { _, _ in syncAppIconBadge() }
        .onChange(of: pendingInviteBadgeCount) { _, _ in syncAppIconBadge() }
        .onReceive(NotificationCenter.default.publisher(for: ShareCalShareAcceptanceProgressSignal.startedNotificationName)) { notification in
            showAcceptanceStarted(ownerID: ShareCalShareAcceptanceProgressSignal.ownerID(in: notification))
        }
        .onReceive(NotificationCenter.default.publisher(for: ShareCalShareAcceptanceProgressSignal.failedNotificationName)) { notification in
            guard let ownerID = ShareCalShareAcceptanceProgressSignal.ownerID(in: notification),
                  settings.acceptingShareOwnerID == ownerID else { return }
            settings.acceptingShareOwnerID = nil
            settings.shareAcceptanceFailureMessage = ShareCalShareAcceptanceProgressSignal.message(in: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: ShareAccessRequestSender.uninvitedLinkNotification)) { _ in
            Task { await sendPendingShareAccessRequest() }
        }
        .task {
            // A link tapped on a cold start arrived before the observer above existed.
            await sendPendingShareAccessRequest()
        }
        .onReceive(NotificationCenter.default.publisher(for: ShareCalAcceptedShareSignal.notificationName)) { _ in
            Task {
                checkPendingShareReplacement()
                applyAcceptedPartnerNow()
                await syncAfterAcceptedShareIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ShareCalRemoteChangeSignal.notificationName)) { _ in
            // A CloudKit push reported remote changes. Force a pull (bypassing the
            // time-based automatic-sync throttle) so a recent sync doesn't cause us to
            // skip and miss the partner activity — and its local notifications — the
            // push just told us about. Still honor the existing-iCloud-data recovery
            // decision: never sync/merge while it is unresolved — and use the core
            // decision (not the prompt-presentation-narrowed gate) so an async push
            // can't slip through the window when the sheet isn't currently on screen.
            Task {
                guard !hasUnresolvedExistingICloudRecoveryDecision else { return }
                await runForegroundSync(consumingAcceptedShareSignal: false, forceCloudKit: true)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            syncAppIconBadge()
            Task {
                await syncAfterSceneBecameActiveIfNeeded()
                if let cloudKit = services.cloudKitIfAvailable, !hasUnresolvedExistingICloudRecoveryDecision {
                    await ShareAccessRequestSender.adoptApprovedShareIfAny(cloudKit: cloudKit, settings: settings)
                }
            }
        }
        .onChange(of: selectedTab) { _, newTab in
            // Opening Activity, Invites or Settings should reflect the partner's
            // latest comments/accepts/approvals; reuse the throttled path so it stays cheap.
            guard newTab == .activity || newTab == .invites || newTab == .settings else { return }
            Task {
                await syncAfterSceneBecameActiveIfNeeded()
            }
        }
        .onChange(of: pairingStatus) { _, newStatus in
            if newStatus == .notPaired {
                // A later pairing, even with the same person, starts the guide over.
                settings.sentInviteBackToOwnerID = nil
                settings.shareBackPromptShownForOwnerID = nil
            }
            if newStatus != .waitingForYouToShare, activeRootSheet == .shareBackPrompt {
                // "Send yours back" only makes sense while I hold their share alone.
                activeRootSheet = nil
            }
            guard newStatus == .paired || newStatus == .waitingForYouToShare else { return }
            Task {
                await reevaluateRootSheetFlow()
            }
        }
        .onChange(of: settings.syncPhase) { _, newPhase in
            guard newPhase != .syncing else { return }
            Task {
                // A link accepted during a screen-triggered sync waits for it to end.
                await syncAfterAcceptedShareIfNeeded()
                if pairingStatus == .waitingForYouToShare {
                    await reevaluateRootSheetFlow()
                }
            }
        }
        .onChange(of: activeRootSheet) { _, newSheet in
            guard newSheet == nil else { return }
            Task {
                await reevaluateRootSheetFlow()
            }
        }
        .sheet(item: $activeRootSheet) { sheet in
            Group {
            switch sheet {
            case .initialProfilePrompt:
                InitialProfilePromptSheet(
                    initialNickname: settings.currentDisplayName,
                    onSave: { nickname in
                        settings.currentDisplayName = nickname
                        settings.hasCompletedInitialProfilePrompt = true
                    },
                    onSkip: {
                        settings.currentDisplayName = PairingSettingsPolicy.randomDisplayName()
                        settings.hasCompletedInitialProfilePrompt = true
                    }
                )
            case .existingICloudDataRecovery:
                ExistingICloudDataRecoverySheet(
                    onDelete: {
                        try await deleteExistingICloudData()
                    },
                    onKeep: {
                        try await continueUsingExistingICloudData()
                    }
                )
            case .partnerNotePrompt:
                PartnerNotePromptSheet(
                    initialNote: settings.partnerNoteName,
                    onSave: { note in
                        settings.partnerNoteName = note
                        settings.hasPromptedPartnerNoteForCurrentPairing = true
                    },
                    onSkip: {
                        settings.partnerNoteName = ""
                        settings.hasPromptedPartnerNoteForCurrentPairing = true
                    }
                )
            case .pairingSafetyNotice:
                PairingSafetyNoticeSheet {
                    settings.hasShownPairingSafetyNoticeForCurrentPairing = true
                }
            case .shareBackPrompt:
                ShareBackPromptSheet(
                    partnerName: PairingGuidePolicy.knownPartnerName(
                        partnerNoteName: settings.partnerNoteName,
                        partnerSyncedDisplayName: settings.partnerSyncedDisplayName
                    ),
                    onSendBack: {
                        settings.shareBackPromptShownForOwnerID = settings.partnerShareOwnerID
                        settingsFocus = .shareBack
                        selectedTab = .settings
                    },
                    onLater: {
                        settings.shareBackPromptShownForOwnerID = settings.partnerShareOwnerID
                    }
                )
            }
            }
            .environment(settings)
            .environment(services)
        }
        .alert(
            settings.strings.pairingReplacementTitle,
            isPresented: Binding(
                get: { pendingReplacementOwnerID != nil },
                set: { if !$0 { pendingReplacementOwnerID = nil } }
            )
        ) {
            Button(settings.strings.pairingReplacementConfirmButton, role: .destructive) {
                Task { await confirmShareReplacement() }
            }
            Button(settings.strings.cancelButton, role: .cancel) {
                cancelShareReplacement()
            }
        } message: {
            Text(settings.strings.pairingReplacementMessage(currentPartner: settings.partnerStatusDisplayName))
        }
        .alert(settings.strings.pairingConflictTitle, isPresented: $showPairingConflictAlert) {
            if let conflict = settings.pairingConflict {
                ForEach(TwoPersonPairingConflictPresentationPolicy.candidateIDs(conflict), id: \.self) { candidateID in
                    Button(settings.strings.keepPartnerButton(conflictCandidateDisplayName(candidateID))) {
                        Task { await resolvePairingConflict(keeping: candidateID, conflict: conflict) }
                    }
                }
            }
            Button(settings.strings.cancelButton, role: .cancel) {}
        } message: {
            Text(pairingConflictMessage)
        }
        .onChange(of: settings.pairingConflict) { _, newConflict in
            showPairingConflictAlert = newConflict != nil
        }
    }

    private var pairingConflictMessage: String {
        switch settings.pairingConflict {
        case .outgoingIncomingMismatch:
            settings.strings.pairingConflictMismatchMessage
        case .multipleIncomingShares:
            settings.strings.pairingConflictMultipleIncomingMessage
        case .multipleOutgoingParticipants:
            settings.strings.pairingConflictMultipleOutgoingMessage
        case nil:
            ""
        }
    }

    private func conflictCandidateDisplayName(_ candidateID: String) -> String {
        if candidateID == settings.partnerShareOwnerID {
            return settings.partnerDisplayName
        }
        return String(candidateID.suffix(8))
    }

    /// The App Store rating prompt, at most once per happy moment (`ReviewPromptPolicy`):
    /// day 7 of the pairing, or the partner's first comment. Waits a moment so the
    /// comment or the calendar is on screen first, and never covers a sheet or alert.
    @MainActor
    private func requestReviewAtHappyMomentIfNeeded() async {
        // A DMG install has no App Store page behind it to rate.
        guard !DirectDistribution.isEnabled,
              ReviewPromptPolicy.isAllowed(launchArguments: ProcessInfo.processInfo.arguments) else { return }
        try? await Task.sleep(for: .seconds(2))
        guard scenePhase == .active,
              activeRootSheet == nil,
              pendingReplacementOwnerID == nil,
              !showPairingConflictAlert,
              let moment = ReviewPromptPolicy.moment(
                  isPaired: pairingStatus == .paired,
                  pairingDate: settings.pairingDate,
                  currentMemberID: settings.currentMemberID,
                  partnerShareOwnerID: settings.partnerShareOwnerID,
                  comments: comments,
                  promptedMoments: settings.reviewPromptedMoments,
                  lastPromptAt: settings.lastReviewPromptAt
              ) else { return }
        settings.markReviewPrompted(moment)
        requestReview()
    }

    @MainActor
    /// Sends the request to join for an uninvited invite-only link that was tapped.
    private func sendPendingShareAccessRequest() async {
        guard let cloudKit = services.cloudKitIfAvailable,
              let link = ShareAccessRequestSender.consumeUninvitedLink() else { return }
        guard case .url(let url) = link else {
            // The tapped link reached us without its URL: only the paste box can ask.
            settings.shareAcceptanceFailureMessage = settings.strings.shareAccessRequestNeedsPastedLink
            return
        }
        do {
            let sent = try await ShareAccessRequestSender.send(url: url, cloudKit: cloudKit, settings: settings)
            if !sent {
                settings.shareAcceptanceFailureMessage = settings.strings.inviteLinkFailure(.inviteOnly)
            }
        } catch {
            settings.shareAcceptanceFailureMessage = settings.strings.shareAccessRequestSendFailed(
                CloudKitSharingFailureMessage.userFacingMessage(for: error)
            )
        }
    }

    private func checkPendingShareReplacement() {
        if let incomingOwnerID = ShareCalPendingShareReplacement.incomingOwnerID {
            pendingReplacementOwnerID = incomingOwnerID
        }
    }

    /// `onChange` alone misses two cases: a persisted conflict at launch (no
    /// change event fires for the initial value) and a re-detected identical
    /// conflict after the user cancelled (Equatable-same values don't fire).
    @MainActor
    private func representPairingConflictIfNeeded() {
        if settings.pairingConflict != nil {
            showPairingConflictAlert = true
        }
    }

    @MainActor
    private func cancelShareReplacement() {
        ShareCalPendingShareReplacement.clear()
        pendingReplacementOwnerID = nil
    }

    @MainActor
    private func confirmShareReplacement() async {
        guard let pending = ShareCalPendingShareReplacement.consume() else {
            pendingReplacementOwnerID = nil
            return
        }
        pendingReplacementOwnerID = nil
        guard let cloudKit = services.cloudKitIfAvailable else { return }

        do {
            let ownerIDsToPurge = ICloudSharingTeardownPolicy.localOwnerIDsToPurge(
                partnerShareOwnerID: settings.partnerShareOwnerID
            )
            if let oldPartnerID = settings.partnerShareOwnerID {
                try await cloudKit.deleteAcceptedSharedZones(ownerIDs: [oldPartnerID])
            }
            try await cloudKit.removeOutgoingShareParticipants(keeping: pending.incomingOwnerID)
            try await cloudKit.purgeExPartnerRecordsFromPrivateZone(currentMemberID: settings.currentMemberID)
            try ShareCalLocalDataCleanupService.purgeSharedOwnerData(
                ownerMemberIDs: ownerIDsToPurge,
                modelContext: modelContext
            )
            settings.partnerShareOwnerID = nil
            clearPartnerPairingState()
            settings.pairingConflict = nil

            try await cloudKit.acceptShare(metadata: pending.metadata)
            ShareCalAcceptedShareSignal.markAccepted(partnerOwnerID: pending.incomingOwnerID)
            await syncAfterAcceptedShareIfNeeded()
        } catch {
            settings.lastSyncError = CloudKitSharingFailureMessage.userFacingMessage(for: error)
        }
    }

    @MainActor
    private func resolvePairingConflict(
        keeping keptID: String,
        conflict: TwoPersonPairingConflict
    ) async {
        guard let cloudKit = services.cloudKitIfAvailable else { return }
        do {
            let previousPartnerID = settings.partnerShareOwnerID
            switch conflict {
            case .outgoingIncomingMismatch(_, let incomingOwnerIDs):
                // Whoever is kept: every other participant leaves my share, and
                // every incoming zone not owned by the kept person is left.
                try await cloudKit.removeOutgoingShareParticipants(keeping: keptID)
                try await leaveSharedZones(
                    ownerIDs: incomingOwnerIDs.filter { $0 != keptID },
                    cloudKit: cloudKit
                )
                settings.partnerShareOwnerID = incomingOwnerIDs.contains(keptID) ? keptID : nil
            case .multipleIncomingShares(let ownerIDs):
                try await leaveSharedZones(ownerIDs: ownerIDs.filter { $0 != keptID }, cloudKit: cloudKit)
                settings.partnerShareOwnerID = keptID
            case .multipleOutgoingParticipants:
                try await cloudKit.removeOutgoingShareParticipants(keeping: keptID)
                if previousPartnerID != nil, previousPartnerID != keptID {
                    settings.partnerShareOwnerID = nil
                }
            }
            // Keeping someone other than the previous partner is a replacement:
            // the old partner's nickname, avatar and pairing date must not carry
            // over to the new person.
            if let previousPartnerID, previousPartnerID != settings.partnerShareOwnerID {
                clearPartnerPairingState()
                try await cloudKit.purgeExPartnerRecordsFromPrivateZone(currentMemberID: settings.currentMemberID)
                try ShareCalLocalDataCleanupService.purgeSharedOwnerData(
                    ownerMemberIDs: ICloudSharingTeardownPolicy.localOwnerIDsToPurge(partnerShareOwnerID: previousPartnerID),
                    modelContext: modelContext
                )
            }
            settings.pairingConflict = nil
            await runForegroundSync(consumingAcceptedShareSignal: false, forceCloudKit: true)
        } catch {
            settings.lastSyncError = CloudKitSharingFailureMessage.userFacingMessage(for: error)
        }
    }

    /// Forgets everything tied to the previous partner so a new pairing starts
    /// clean (nickname note, synced profile, pairing date, one-time notices).
    /// Callers set `partnerShareOwnerID` themselves.
    @MainActor
    private func clearPartnerPairingState() {
        settings.partnerSyncedDisplayName = nil
        settings.clearPartnerAvatars()
        settings.partnerNoteName = ""
        settings.hasPromptedPartnerNoteForCurrentPairing = false
        settings.hasShownPairingSafetyNoticeForCurrentPairing = false
        settings.clearPairingDate()
    }

    @MainActor
    private func leaveSharedZones(
        ownerIDs: [String],
        cloudKit: CloudKitCoupleSpaceService
    ) async throws {
        guard !ownerIDs.isEmpty else { return }
        try await cloudKit.deleteAcceptedSharedZones(ownerIDs: ownerIDs)
        try ShareCalLocalDataCleanupService.purgeSharedOwnerData(
            ownerMemberIDs: Set(ownerIDs),
            modelContext: modelContext
        )
    }

    /// Core data-safety fact: the existing-iCloud-data recovery decision is still
    /// unresolved and the local state looks fresh, so an automatic sync would risk
    /// merging before the user decides. Independent of whether the prompt is on screen.
    private var hasUnresolvedExistingICloudRecoveryDecision: Bool {
        ExistingICloudDataRecoveryPolicy.shouldDeferAutomaticSync(
            hasResolvedPrompt: settings.hasResolvedExistingICloudDataPrompt,
            hasStartedPairing: settings.hasStartedPairing,
            partnerShareOwnerID: settings.partnerShareOwnerID,
            outgoingShareParticipantIDs: settings.outgoingShareParticipantIDs,
            lastSyncAt: settings.lastSyncAt
        )
    }


    /// Once per launch, before asking for a nickname, take the one this Apple ID already
    /// has in the cloud (pairing-sync-integrity 0012).
    private func adoptCloudProfileBeforePromptIfNeeded() async {
        guard activeRootSheet == nil,
              InitialProfileCloudLookupPolicy.shouldLookUp(
                  localDisplayName: settings.currentDisplayName,
                  isCloudKitAvailable: services.cloudKitIfAvailable != nil,
                  hasAlreadyLookedUp: hasLookedUpCloudProfile
              ),
              let cloudKit = services.cloudKitIfAvailable else { return }
        hasLookedUpCloudProfile = true
        isLookingUpCloudProfile = true
        defer { isLookingUpCloudProfile = false }
        await ExistingICloudDataIdentityRecovery.restoreOwnProfile(cloudKit: cloudKit, settings: settings)
    }

    private func presentInitialProfilePromptIfNeeded() {
        guard activeRootSheet == nil else { return }
        if PairingSettingsPolicy.normalizedDisplayName(settings.currentDisplayName) != nil {
            if !settings.hasCompletedInitialProfilePrompt {
                settings.hasCompletedInitialProfilePrompt = true
            }
            return
        }
        if settings.hasCompletedInitialProfilePrompt {
            settings.hasCompletedInitialProfilePrompt = false
        }
        activeRootSheet = .initialProfilePrompt
    }

    private func presentPartnerNotePromptIfNeeded() {
        guard activeRootSheet == nil else { return }
        guard pairingStatus == .paired else { return }
        guard !settings.hasPromptedPartnerNoteForCurrentPairing else { return }
        activeRootSheet = .partnerNotePrompt
    }

    private func presentPairingSafetyNoticeIfNeeded() {
        guard activeRootSheet == nil else { return }
        guard PairingSafetyEducationPolicy.shouldPresentNotice(
            pairingStatus: pairingStatus,
            hasPromptedPartnerNoteForCurrentPairing: settings.hasPromptedPartnerNoteForCurrentPairing,
            hasShownPairingSafetyNoticeForCurrentPairing: settings.hasShownPairingSafetyNoticeForCurrentPairing
        ) else { return }
        activeRootSheet = .pairingSafetyNotice
    }

    private func presentShareBackPromptIfNeeded() {
        guard activeRootSheet == nil else { return }
        // Smoke runs drive both simulators by launch arguments; keep the sheet off them.
        guard ShareCalLaunchDiagnosticPolicy.seedProfileName() == nil else { return }
        // Wait for the sync that found the partner's share to also bring their profile,
        // so the sheet opens with their name rather than "TA". Re-run when it finishes.
        guard settings.syncPhase != .syncing else { return }
        guard PairingGuidePolicy.shouldPresentShareBackPrompt(
            status: pairingStatus,
            partnerShareOwnerID: settings.partnerShareOwnerID,
            sentInviteBackToOwnerID: settings.sentInviteBackToOwnerID,
            shareBackPromptShownForOwnerID: settings.shareBackPromptShownForOwnerID
        ) else { return }
        activeRootSheet = .shareBackPrompt
    }

    @MainActor
    private func presentExistingICloudDataPromptIfNeeded() async {
        guard activeRootSheet == nil else { return }
        guard !settings.hasResolvedExistingICloudDataPrompt else {
            hasEvaluatedExistingICloudDataPrompt = true
            return
        }

        let shouldProbe = ExistingICloudDataRecoveryPolicy.shouldDeferAutomaticSync(
            hasResolvedPrompt: settings.hasResolvedExistingICloudDataPrompt,
            hasStartedPairing: settings.hasStartedPairing,
            partnerShareOwnerID: settings.partnerShareOwnerID,
            outgoingShareParticipantIDs: settings.outgoingShareParticipantIDs,
            lastSyncAt: settings.lastSyncAt
        )
        guard shouldProbe else {
            hasEvaluatedExistingICloudDataPrompt = true
            return
        }
        guard settings.hasCompletedInitialProfilePrompt else { return }
        guard let cloudKit = services.cloudKitIfAvailable else {
            hasEvaluatedExistingICloudDataPrompt = true
            settings.hasResolvedExistingICloudDataPrompt = true
            return
        }

        let snapshot = await cloudKit.existingICloudDataSnapshot()
        if snapshot.lookupFailed {
            return
        }
        hasEvaluatedExistingICloudDataPrompt = true
        if ExistingICloudDataRecoveryPolicy.shouldPresent(
            snapshot: snapshot,
            hasCompletedInitialProfilePrompt: settings.hasCompletedInitialProfilePrompt,
            hasResolvedPrompt: settings.hasResolvedExistingICloudDataPrompt,
            hasStartedPairing: settings.hasStartedPairing,
            partnerShareOwnerID: settings.partnerShareOwnerID,
            outgoingShareParticipantIDs: settings.outgoingShareParticipantIDs,
            lastSyncAt: settings.lastSyncAt
        ) {
            // My device in use already keeps its settings here: this is a second device
            // (or a reinstall) of the same Apple ID, so carry on with the data instead of
            // offering to delete what that device runs on (pairing-sync-integrity 0013).
            let ownSettings = try? await cloudKit.fetchOwnSettings()
            if ExistingICloudDataSecondDevicePolicy.continuesWithoutAsking(ownSettingsExist: ownSettings != nil),
               (try? await continueUsingExistingICloudData()) != nil {
                return
            }
            activeRootSheet = .existingICloudDataRecovery
            return
        }
        settings.hasResolvedExistingICloudDataPrompt = true
    }

    @MainActor
    private func reevaluateRootSheetFlow() async {
        purgeLegacyLocalDataIfNeeded()
        checkPendingShareReplacement()
        representPairingConflictIfNeeded()
        await adoptCloudProfileBeforePromptIfNeeded()
        // Another pass is still looking up the cloud nickname; it decides the prompt.
        guard !isLookingUpCloudProfile else { return }
        presentInitialProfilePromptIfNeeded()
        guard activeRootSheet == nil else { return }
        await syncAfterAcceptedShareIfNeeded()
        await presentExistingICloudDataPromptIfNeeded()
        presentPartnerNotePromptIfNeeded()
        presentPairingSafetyNoticeIfNeeded()
        presentShareBackPromptIfNeeded()
    }

    /// Shows the accepted partner (step 3) at once instead of after a running sync
    /// finishes; the bump makes that sync drop its pre-accept view of the pairing.
    /// Apple's accept takes seconds; show the next step now and, while it runs, make the
    /// link I will send back so that sheet opens at once. Neither needs the accept: the
    /// card only reads `acceptingShareOwnerID`, and my share exists apart from theirs.
    @MainActor
    private func showAcceptanceStarted(ownerID: String?) {
        guard let ownerID, settings.partnerShareOwnerID == nil else { return }
        settings.shareAcceptanceFailureMessage = nil
        settings.acceptingShareOwnerID = ownerID
        guard settings.outgoingShareParticipantIDs.isEmpty,
              settings.hasSyncedMemberID,
              let cloudKit = services.cloudKitIfAvailable else { return }
        let ownerMemberID = settings.currentMemberID
        ShareCalOutgoingSharePrewarm.shared.start(key: ownerMemberID) {
            try await cloudKit.prepareShare(ownerMemberID: ownerMemberID)
        }
    }

    @MainActor
    private func applyAcceptedPartnerNow() {
        settings.acceptingShareOwnerID = nil
        settings.shareAcceptanceFailureMessage = nil
        guard let ownerID = ShareCalAcceptedShareSignal.pendingPartnerOwnerID(),
              ownerID != MemberIDPolicy.normalized(settings.partnerShareOwnerID) else { return }
        settings.localPairingChangeCount += 1
        settings.iCloudSharingEnabled = true
        settings.partnerShareOwnerID = ownerID
    }

    @MainActor
    private func syncAfterAcceptedShareIfNeeded() async {
        guard ShareCalAcceptedShareSignal.hasPending() else { return }
        await runForegroundSync(consumingAcceptedShareSignal: true)
    }

    @MainActor
    private func syncAfterSceneBecameActiveIfNeeded(now: Date = .now) async {
        // Never auto-sync while the existing-iCloud-data recovery decision is unresolved,
        // regardless of whether the prompt is currently on screen.
        guard !hasUnresolvedExistingICloudRecoveryDecision else { return }
        let hasPendingAcceptedShare = ShareCalAcceptedShareSignal.hasPending()
        guard ForegroundSyncPolicy.shouldRunAutomaticSync(
            lastSyncAt: settings.lastSyncAt,
            now: now,
            syncPhase: settings.syncPhase,
            hasPendingAcceptedShare: hasPendingAcceptedShare
        ) else { return }

        await runForegroundSync(consumingAcceptedShareSignal: hasPendingAcceptedShare)
    }

    @MainActor
    @discardableResult
    private func runForegroundSync(
        consumingAcceptedShareSignal: Bool,
        forceCloudKit: Bool = false
    ) async -> Bool {
        guard !isRunningForegroundSync else { return false }
        guard settings.syncPhase != .syncing else { return false }
        if consumingAcceptedShareSignal {
            guard ShareCalAcceptedShareSignal.consumePending() else { return false }
            settings.iCloudSharingEnabled = true
            if let partnerOwnerID = ShareCalAcceptedShareSignal.consumePendingPartnerOwnerID() {
                settings.partnerShareOwnerID = partnerOwnerID
            }
        }

        isRunningForegroundSync = true
        defer { isRunningForegroundSync = false }

        let coordinator = SyncCoordinator(
            calendarAccess: services.calendarAccess,
            eventMirrorService: services.eventMirrorService,
            cloudKit: services.cloudKitIfAvailable
        )
        // Own task, like `SyncCoordinator.syncIfIdle`: the root `.task` that can start
        // this must not cancel a sync that is already talking to CloudKit.
        await Task {
            await coordinator.foregroundSync(
                modelContext: modelContext,
                settings: settings,
                forceCloudKit: consumingAcceptedShareSignal || forceCloudKit
            )
        }.value
        representPairingConflictIfNeeded()
        if ShareCalAcceptedShareSignal.hasPending() {
            // A share accepted while this sync ran was skipped by the guards above;
            // pick it up now. The task runs after `isRunningForegroundSync` is reset.
            Task { await syncAfterAcceptedShareIfNeeded() }
        }
        return true
    }

    @MainActor
    private func continueUsingExistingICloudData() async throws {
        settings.lastSyncError = nil
        settings.iCloudSharingEnabled = true
        if let cloudKit = services.cloudKitIfAvailable {
            await ExistingICloudDataIdentityRecovery.restore(cloudKit: cloudKit, settings: settings)
        }
        let didRun = await runForegroundSync(consumingAcceptedShareSignal: false, forceCloudKit: true)
        guard didRun else {
            let message = settings.strings.cloudKitSyncDisabledLocalBuild
            throw NSError(domain: "ShareCal", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        if settings.syncPhase == .failed {
            let message = settings.lastSyncError ?? settings.strings.cloudKitSyncDisabledLocalBuild
            throw NSError(domain: "ShareCal", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        settings.hasResolvedExistingICloudDataPrompt = true
    }

    @MainActor
    private func deleteExistingICloudData() async throws {
        guard let cloudKit = services.cloudKitIfAvailable else {
            throw NSError(
                domain: "ShareCal",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: settings.strings.iCloudSharingUnavailableLocalBuild]
            )
        }

        ShareCalOutgoingSharePrewarm.shared.discard()
        try await cloudKit.deleteICloudData(ownerMemberID: settings.currentMemberID)
        try ShareCalLocalDataCleanupService.purge(modelContext: modelContext)
        settings.clearPairingState()
        settings.lastSyncAt = nil
        settings.lastSyncError = nil
        settings.syncPhase = .idle
        settings.hasResolvedExistingICloudDataPrompt = true
    }

    /// One-time SwiftData wipe after the legacy local-owner-UUID state reset:
    /// cached mirrors/comments are keyed by the old identity and re-sync cleanly.
    @MainActor
    private func purgeLegacyLocalDataIfNeeded() {
        guard settings.consumeLegacyLocalDataPurgeFlag() else { return }
        do {
            try ShareCalLocalDataCleanupService.purge(modelContext: modelContext)
        } catch {
            settings.lastSyncError = error.localizedDescription
        }
    }
}
