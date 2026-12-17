import AVFoundation
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum MomentsFeedScope: String, CaseIterable, Identifiable {
    case general
    case friends
    case live

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "عام"
        case .friends: return "خاص"
        case .live: return "مباشر"
        }
    }

    var emptyTitle: String {
        switch self {
        case .general: return "لا توجد لحظات بعد"
        case .friends: return "لا لحظات من أصدقائك بعد"
        case .live: return "لا بث ظاهر الآن"
        }
    }

    var emptyDetail: String {
        switch self {
        case .general: return "التقط أول لحظة لك وشاركها مع من حولك."
        case .friends: return "لحظات الأصدقاء المضافين تظهر هنا."
        case .live: return "يظهر هنا من يبث الآن من أصدقائك والعام."
        }
    }
}

struct MomentComment: Codable, Equatable, Identifiable {
    var id: String
    var text: String
    var at: String
    var creator: Bool
}

struct MomentEngagement: Codable, Equatable {
    var liked: Bool
    var likes: Int
    var comments: [MomentComment]

    static let empty = MomentEngagement(liked: false, likes: 0, comments: [])
}

enum MomentPublishDraft: Equatable {
    case image(UIImage)
    case video(Data, String, String)
}

enum MomentLocalStore {
    static func load(_ id: String) -> MomentEngagement {
        if let data = UserDefaults.standard.data(forKey: key(id)),
           let decoded = try? JSONDecoder().decode(MomentEngagement.self, from: data) {
            return decoded
        }
        let liked = UserDefaults.standard.bool(forKey: "moment:\(id):liked")
        let oldComments = UserDefaults.standard.stringArray(forKey: "moment:\(id):comments") ?? []
        return MomentEngagement(
            liked: liked,
            likes: liked ? 1 : 0,
            comments: oldComments.map { text in
                MomentComment(id: UUID().uuidString, text: text, at: "", creator: false)
            }
        )
    }

    static func save(_ id: String, _ value: MomentEngagement) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key(id))
        }
    }

    static func remove(_ id: String) {
        UserDefaults.standard.removeObject(forKey: key(id))
        UserDefaults.standard.removeObject(forKey: "moment:\(id):liked")
        UserDefaults.standard.removeObject(forKey: "moment:\(id):comments")
    }

    private static func key(_ id: String) -> String { "moment:\(id)" }
}

@MainActor
final class MomentsFeedViewModel: ObservableObject {
    @Published var scope: MomentsFeedScope = .general
    @Published private(set) var phase: ScreenPhase<[Moment]> = .loading
    @Published var captureMessage: String?
    @Published var isCapturing = false
    @Published var selectedMomentId: String?
    @Published var engagement = MomentEngagement.empty
    @Published var commentOpen = false
    @Published var commentDraft = ""
    @Published var isDeleting = false

    @Published var draft: MomentPublishDraft?
    @Published var publish = MomentPublishOptions()
    @Published var followingPeople: [FollowPerson] = []

    private var allMoments: [Moment] = []
    private var followingIds: Set<String> = []
    private var countedViews = Set<String>()
    private var myUserId = ""

    var selectedMoment: Moment? {
        guard let selectedMomentId else { return nil }
        return allMoments.first { $0.id == selectedMomentId }
    }

    func isOwner(_ userId: String?) -> Bool {
        guard let userId, !userId.isEmpty, let owner = selectedMoment?.userId, !owner.isEmpty else { return false }
        return owner == userId
    }

    func canFollow(_ userId: String?) -> Bool {
        guard let userId, !userId.isEmpty, let owner = selectedMoment?.userId, !owner.isEmpty else { return false }
        return owner != userId
    }

    func isFollowingSelected(_ ids: Set<String>) -> Bool {
        guard let owner = selectedMoment?.userId, !owner.isEmpty else { return false }
        return ids.contains(owner)
    }

    func syncFollowing(_ ids: Set<String>) {
        followingIds = ids
        applyScope()
    }

    func applyOwnIdentity(from profile: Profile?) {
        guard let profile else { return }
        allMoments = allMoments.map { moment in
            let mine = !profile.id.isEmpty && moment.userId == profile.id
            let sameHandle = !profile.username.isEmpty
                && moment.username.compare(profile.username, options: .caseInsensitive) == .orderedSame
            guard mine || sameHandle else { return moment }
            var next = moment
            if next.userId.isEmpty { next.userId = profile.id }
            if next.username.isEmpty { next.username = profile.username }
            if next.displayName.isEmpty, let name = profile.displayName, !name.isEmpty {
                next.displayName = name
            }
            if let url = profile.avatarUrl { next.avatarUrl = url }
            return next
        }
        applyScope()
    }

    func load(using client: ZohorAPIClient?, userId: String? = nil) async {
        if let userId { myUserId = userId }
        guard let client else {
            phase = .error("تعذر تحميل اللحظات.")
            return
        }
        if allMoments.isEmpty {
            phase = .loading
        }
        do {
            async let fetchedMoments = client.listMoments()
            async let fetchedFollowing = client.listFollowingIds()
            allMoments = try await fetchedMoments
            followingIds = Set(try await fetchedFollowing)
            applyScope()
            await refreshEngagement(using: client)
        } catch {
            if allMoments.isEmpty {
                phase = .error((error as? LocalizedError)?.errorDescription ?? "تعذر تحميل اللحظات.")
            }
        }
    }

    func applyScope() {
        let items: [Moment]
        switch scope {
        case .general:
            items = allMoments.filter(\.isPublic)
        case .friends:
            items = allMoments.filter { moment in
                if moment.userId == myUserId {
                    return moment.isPrivate || !moment.isPublic
                }
                if followingIds.contains(moment.userId) { return true }
                return !moment.isPublic
            }
        case .live:
            items = []
        }
        if selectedMomentId == nil || !items.contains(where: { $0.id == selectedMomentId }) {
            selectedMomentId = items.first?.id
        }
        phase = items.isEmpty ? .empty : .populated(items)
    }

    func beginPublish(_ draft: MomentPublishDraft, mapFirst: Bool = false) {
        self.draft = draft
        publish = MomentPublishOptions(isPublic: !mapFirst, isPrivate: false, onMap: mapFirst, audienceIds: [])
        captureMessage = nil
    }

    func cancelPublish() {
        draft = nil
        publish = MomentPublishOptions()
    }

    func loadFollowingPeople(using client: ZohorAPIClient?) async {
        followingPeople = (try? await client?.listFollowPeople(.following)) ?? []
    }

    func confirmPublish(using client: ZohorAPIClient?, latitude: Double? = nil, longitude: Double? = nil) async {
        guard let draft else { return }
        guard publish.hasDestination else {
            captureMessage = "اختر وجهة نشر واحدة على الأقل."
            return
        }
        var options = publish
        var mapSkipped = false
        if options.onMap, latitude == nil || longitude == nil {
            let hasOther = options.isPublic || options.isPrivate || !options.audienceIds.isEmpty
            if hasOther {
                options.onMap = false
                mapSkipped = true
            } else {
                captureMessage = "الخريطة تحتاج الموقع. فعّل الموقع ثم أعد النشر."
                return
            }
        }
        switch draft {
        case .image(let image):
            guard let data = image.jpegData(compressionQuality: 0.82) else {
                captureMessage = "تعذر قراءة الصورة."
                return
            }
            await upload(data: data, filename: "moment.jpg", mimeType: "image/jpeg", using: client, latitude: latitude, longitude: longitude, options: options)
        case .video(let data, let filename, let mime):
            await upload(data: data, filename: filename, mimeType: mime, using: client, latitude: latitude, longitude: longitude, options: options)
        }
        if mapSkipped, captureMessage == nil {
            captureMessage = "انحفظت اللحظة. ما طلعت في الخريطة لأن الموقع غير متاح."
        }
    }

    private func upload(
        data: Data,
        filename: String,
        mimeType: String,
        using client: ZohorAPIClient?,
        latitude: Double?,
        longitude: Double?,
        options: MomentPublishOptions
    ) async {
        guard let client else {
            captureMessage = "تعذر رفع اللحظة."
            return
        }
        isCapturing = true
        captureMessage = nil
        defer { isCapturing = false }
        do {
            let url = try await client.uploadMomentMedia(data: data, filename: filename, mimeType: mimeType)
            try await client.createMoment(
                mediaUrl: url,
                description: options.descriptionText,
                options: options,
                latitude: latitude,
                longitude: longitude
            )
            draft = nil
            publish = MomentPublishOptions()
            await load(using: client)
        } catch {
            if case .server(let code, _, _) = error as? ZohorAPIError, code == "map_insert_failed" {
                draft = nil
                publish = MomentPublishOptions()
                await load(using: client)
            }
            captureMessage = (error as? LocalizedError)?.errorDescription ?? "تعذر رفع اللحظة."
        }
    }

    func refreshEngagement(using client: ZohorAPIClient?) async {
        guard let id = selectedMomentId else {
            engagement = .empty
            return
        }
        guard let client else {
            engagement = MomentLocalStore.load(id)
            return
        }
        do {
            async let remoteComments = client.listMomentComments(id: id)
            async let liked = client.isMomentLiked(id: id)
            async let counts = client.momentCounts(id: id)
            let comments = try await remoteComments
            let isLiked = await liked
            let source = await counts
            let likes = source?.likes ?? selectedMoment?.likes ?? 0
            let local = MomentLocalStore.load(id)
            var next = MomentEngagement(liked: isLiked || local.liked, likes: max(likes, local.liked ? max(local.likes, 1) : likes), comments: comments)
            if next.comments.isEmpty, !local.comments.isEmpty {
                next.comments = local.comments
            }
            engagement = next
            MomentLocalStore.save(id, next)
            if let source, let index = allMoments.firstIndex(where: { $0.id == id }) {
                allMoments[index].likes = source.likes
                allMoments[index].comments = source.comments
                allMoments[index].views = source.views
            }
        } catch {
            engagement = MomentLocalStore.load(id)
        }
    }

    func recordView(using client: ZohorAPIClient?) {
        guard let id = selectedMomentId else { return }
        guard countedViews.insert(id).inserted else { return }
        Task {
            guard let views = await client?.recordMomentView(id: id) else { return }
            guard let index = allMoments.firstIndex(where: { $0.id == id }) else { return }
            allMoments[index].views = views
            applyScope()
        }
    }

    func toggleLike(using client: ZohorAPIClient?) {
        guard let id = selectedMomentId else { return }
        let liked = !engagement.liked
        engagement.liked = liked
        engagement.likes = max(0, engagement.likes + (liked ? 1 : -1))
        MomentLocalStore.save(id, engagement)
        Task {
            await client?.setMomentLiked(id: id, liked: liked)
            await refreshEngagement(using: client)
            if engagement.liked != liked {
                engagement.liked = liked
                engagement.likes = max(engagement.likes, liked ? 1 : 0)
                MomentLocalStore.save(id, engagement)
            }
        }
    }

    func submitComment(asCreator: Bool, using client: ZohorAPIClient?) {
        let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = selectedMomentId, !text.isEmpty else { return }
        commentDraft = ""
        commentOpen = true
        let pending = MomentComment(id: UUID().uuidString, text: text, at: "", creator: asCreator)
        engagement.comments.append(pending)
        MomentLocalStore.save(id, engagement)
        Task {
            do {
                try await client?.addMomentComment(id: id, text: text)
            } catch {
                captureMessage = (error as? LocalizedError)?.errorDescription ?? "تعذر إرسال التعليق."
            }
            let kept = engagement.comments
            await refreshEngagement(using: client)
            if !engagement.comments.contains(where: { $0.text == text }) {
                engagement.comments = kept
                MomentLocalStore.save(id, engagement)
            }
        }
    }

    func deleteSelected(using client: ZohorAPIClient?) async {
        guard let moment = selectedMoment else { return }
        guard let client else {
            captureMessage = "تعذر حذف اللحظة."
            return
        }
        isDeleting = true
        captureMessage = nil
        defer { isDeleting = false }
        do {
            try await client.deleteMoment(id: moment.id, mediaUrl: moment.mediaUrl)
            allMoments.removeAll { $0.id == moment.id }
            MomentLocalStore.remove(moment.id)
            commentOpen = false
            applyScope()
            await refreshEngagement(using: client)
        } catch {
            captureMessage = (error as? LocalizedError)?.errorDescription ?? "تعذر حذف اللحظة."
        }
    }
}

struct MomentsScreen: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = MomentsFeedViewModel()
    @StateObject private var locator = DeviceLocator()
    @State private var showCapture = false
    @State private var showLahzaKeep = false
    @State private var confirmDelete = false
    @State private var openedAccount: Moment?

    var body: some View {
        ZStack {
            ZohorDusk()

            if let _ = model.draft {
                MomentPublishSheet(
                    options: $model.publish,
                    people: model.followingPeople,
                    isBusy: model.isCapturing,
                    onCancel: { model.cancelPublish() },
                    onTogglePerson: { id in
                        if model.publish.audienceIds.contains(id) {
                            model.publish.audienceIds.remove(id)
                        } else {
                            model.publish.audienceIds.insert(id)
                        }
                    },
                    onSelectAll: {
                        let ids = Set(model.followingPeople.map(\.id))
                        model.publish.audienceIds = model.publish.audienceIds == ids ? [] : ids
                    },
                    onPublish: {
                        Task {
                            var lat: Double?
                            var lng: Double?
                            if model.publish.onMap {
                                locator.prepare()
                                if let point = await locator.current() {
                                    lat = point.latitude
                                    lng = point.longitude
                                }
                            }
                            await model.confirmPublish(using: appState.apiClient, latitude: lat, longitude: lng)
                        }
                    }
                )
            } else if let account = openedAccount {
                PublicAccountScreen(
                    userId: account.userId,
                    username: account.username,
                    displayName: account.displayName,
                    avatarUrl: account.avatarUrl,
                    onClose: { openedAccount = nil }
                )
            } else if showLahzaKeep {
                LahzaKeepFlow(onClose: { showLahzaKeep = false }, onPublish: { image in
                    showLahzaKeep = false
                    model.beginPublish(.image(image))
                })
            } else if showCapture {
                MomentsCaptureStudio(
                    onClose: { showCapture = false },
                    onImage: { image in
                        showCapture = false
                        model.beginPublish(.image(image))
                        Task { await model.loadFollowingPeople(using: appState.apiClient) }
                    },
                    onVideo: { data, filename, mime in
                        showCapture = false
                        model.beginPublish(.video(data, filename, mime))
                        Task { await model.loadFollowingPeople(using: appState.apiClient) }
                    }
                )
            } else {
                VStack(alignment: .trailing, spacing: 0) {
                    MomentsScopeHeader(scope: $model.scope)

                    if let message = model.captureMessage {
                        ZohorInlineNotice(message: message)
                            .padding(.horizontal, 24)
                            .padding(.top, 12)
                    }

                    if model.scope != .live {
                        MomentsPresenceRail(
                            name: appState.profile?.displayName ?? appState.profile?.username ?? "",
                            avatar: appState.profile?.avatarUrl,
                            onCapture: { showCapture = true },
                            onKeep: { showLahzaKeep = true }
                        )
                    }

                    switch model.phase {
                    case .loading:
                        MomentsCoverCopy(scope: model.scope)
                            .accessibilityLabel("جارٍ تجهيز اللحظات")
                        if model.scope != .live {
                            MomentsCoverButton(isBusy: model.isCapturing, action: { showCapture = true }, onKeep: { showLahzaKeep = true })
                        }
                        Spacer(minLength: 8)
                    case .empty:
                        MomentsCoverCopy(scope: model.scope)
                        if model.scope != .live {
                            MomentsCoverButton(isBusy: model.isCapturing, action: { showCapture = true }, onKeep: { showLahzaKeep = true })
                        }
                        Spacer(minLength: 8)
                    case .error(let message):
                        ZohorInlineNotice(message: message, retryTitle: "إعادة المحاولة") {
                            Task { await model.load(using: appState.apiClient) }
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 16)
                        Spacer(minLength: 0)
                        MomentsCoverCopy(scope: model.scope)
                        if model.scope != .live {
                            MomentsCoverButton(isBusy: model.isCapturing, action: { showCapture = true }, onKeep: { showLahzaKeep = true })
                        }
                        Spacer(minLength: 8)
                    case .populated(let moments):
                        MomentsPager(moments: moments, selectedId: $model.selectedMomentId)
                            .overlay(alignment: .trailing) {
                                sideActions
                                    .padding(.trailing, 6)
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                        if model.scope != .live {
                            MomentsCoverButton(isBusy: model.isCapturing, action: { showCapture = true }, onKeep: { showLahzaKeep = true })
                        }
                    }

                    if model.commentOpen {
                        MomentsCommentPanel(
                            comments: model.engagement.comments,
                            text: $model.commentDraft,
                            submit: { model.submitComment(asCreator: model.isOwner(appState.session?.userId), using: appState.apiClient) }
                        )
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await appState.prepareSession()
            model.syncFollowing(appState.followingIds)
            locator.prepare()
            await model.load(using: appState.apiClient, userId: appState.session?.userId)
            model.applyOwnIdentity(from: appState.profile)
            model.recordView(using: appState.apiClient)
        }
        .onChange(of: appState.profile) { _, profile in
            model.applyOwnIdentity(from: profile)
        }
        .onChange(of: appState.followingIds) { _, ids in
            model.syncFollowing(ids)
        }
        .onChange(of: model.scope) { _, _ in
            model.applyScope()
            Task { await model.refreshEngagement(using: appState.apiClient) }
        }
        .onChange(of: model.selectedMomentId) { _, _ in
            Task { await model.refreshEngagement(using: appState.apiClient) }
            model.recordView(using: appState.apiClient)
        }
        .confirmationDialog("حذف اللحظة", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("حذف", role: .destructive) {
                Task { await model.deleteSelected(using: appState.apiClient) }
            }
            Button("إلغاء", role: .cancel) {}
        } message: {
            Text("تُحذف هذه اللحظة نهائيًا.")
        }
    }

    private var sideActions: some View {
        MomentsSideActions(
            ownerName: {
                let display = model.selectedMoment?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !display.isEmpty { return display }
                return model.selectedMoment?.shownName ?? ""
            }(),
            ownerAvatar: model.selectedMoment?.avatarUrl,
            views: model.selectedMoment?.views ?? 0,
            liked: model.engagement.liked,
            likes: model.engagement.likes,
            comments: model.engagement.comments.count,
            isOwner: model.isOwner(appState.session?.userId),
            canFollow: model.canFollow(appState.session?.userId),
            canMessage: model.canFollow(appState.session?.userId),
            following: model.isFollowingSelected(appState.followingIds),
            enabled: model.selectedMoment != nil && !model.isDeleting,
            onOpenAccount: {
                if model.isOwner(appState.session?.userId) {
                    appState.showAccount = true
                } else if let moment = model.selectedMoment {
                    openedAccount = moment
                }
            },
            onLike: { model.toggleLike(using: appState.apiClient) },
            onComment: { model.commentOpen.toggle() },
            onShare: shareSelected,
            onMessage: {
                if let moment = model.selectedMoment {
                    appState.openChat(userId: moment.userId, username: moment.username)
                }
            },
            onFollow: {
                if let userId = model.selectedMoment?.userId {
                    Task { await appState.toggleFollow(userId) }
                }
            },
            onDelete: { confirmDelete = true }
        )
    }

    private func shareSelected() {
        guard let moment = model.selectedMoment else { return }
        let items: [Any] = [moment.mediaUrl, moment.username.isEmpty ? "لحظة" : "لحظة \(moment.username)"]
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController
        else { return }
        var presenter = root
        while let next = presenter.presentedViewController {
            presenter = next
        }
        presenter.present(activity, animated: true)
    }
}

private struct MomentsScopeHeader: View {
    @Binding var scope: MomentsFeedScope

    var body: some View {
        VStack(spacing: 0) {
            LahzaBar(title: "لحظاتك", detail: "اللحظات")
            HStack(spacing: 6) {
                ForEach(MomentsFeedScope.allCases) { item in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            scope = item
                        }
                    } label: {
                        Text(item.title)
                            .font(ZohorFont.body(14))
                            .foregroundStyle(scope == item ? Color(red: 0.07, green: 0.06, blue: 0.05) : .white.opacity(0.72))
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background {
                                Capsule().fill(scope == item ? ZohorTheme.gold : Color.white.opacity(0.06))
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(scope == item ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("عرض اللحظات")
        }
        .padding(.top, 4)
    }
}

private struct MomentsSideActions: View {
    let ownerName: String
    let ownerAvatar: URL?
    let views: Int
    let liked: Bool
    let likes: Int
    let comments: Int
    let isOwner: Bool
    let canFollow: Bool
    let canMessage: Bool
    let following: Bool
    let enabled: Bool
    let onOpenAccount: () -> Void
    let onLike: () -> Void
    let onComment: () -> Void
    let onShare: () -> Void
    let onMessage: () -> Void
    let onFollow: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            MomentsOwnerMark(
                name: ownerName,
                avatarUrl: ownerAvatar,
                canFollow: canFollow,
                following: following,
                onOpen: onOpenAccount,
                onFollow: onFollow
            )
            MomentsSideAction(label: "مشاهدة", count: views, action: {}) {
                ZohorViewMark()
            }
            .disabled(true)
            MomentsSideAction(label: "إعجاب", count: likes, accent: liked, action: onLike) {
                ZohorLikeMark(active: liked)
            }
            MomentsSideAction(label: "تعليق", count: comments, accent: comments > 0, action: onComment) {
                ZohorCommentMark(active: comments > 0)
            }
            MomentsSideAction(label: "مشاركة", action: onShare) {
                ZohorShareMark()
            }
            if canMessage {
                MomentsSideAction(label: "مراسلة", action: onMessage) {
                    ZohorChatMark()
                }
            }
            if isOwner {
                MomentsSideAction(label: "حذف", action: onDelete) {
                    ZohorDeleteMark()
                }
            }
        }
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
        .frame(maxHeight: .infinity, alignment: .center)
        .accessibilityElement(children: .contain)
    }
}

private struct MomentsOwnerMark: View {
    let name: String
    let avatarUrl: URL?
    let canFollow: Bool
    let following: Bool
    let onOpen: () -> Void
    let onFollow: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .bottom) {
                Button(action: onOpen) {
                    PersonPhoto(url: avatarUrl, name: name, size: 44, fill: Color.black.opacity(0.42))
                        .overlay {
                            Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.4)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(name.isEmpty ? "فتح الحساب" : "فتح حساب \(name)")

                if canFollow {
                    Button(action: onFollow) {
                        ZStack {
                            Circle()
                                .fill(following ? Color.white : Color(red: 0.96, green: 0.24, blue: 0.28))
                            Image(systemName: following ? "checkmark" : "plus")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(following ? Color.black.opacity(0.82) : .white)
                        }
                        .frame(width: 18, height: 18)
                        .overlay {
                            Circle().stroke(Color.black.opacity(0.35), lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .offset(y: 8)
                    .accessibilityLabel(following ? "إلغاء المتابعة" : "متابعة")
                }
            }
            .padding(.bottom, canFollow ? 10 : 0)

            if !name.isEmpty {
                Text(name)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.center)
                    .frame(width: 62)
            }
        }
        .frame(width: 62)
    }
}

private struct MomentsSideAction<Mark: View>: View {
    let label: String
    var count: Int? = nil
    var accent: Bool = false
    let action: () -> Void
    @ViewBuilder var mark: () -> Mark
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressed = false

    var body: some View {
        Button {
            if !reduceMotion {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.52)) {
                    pressed = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.70)) {
                        pressed = false
                    }
                }
            }
            action()
        } label: {
            VStack(spacing: 5) {
                mark()
                    .frame(width: 34, height: 34)
                    .scaleEffect(pressed ? 1.16 : 1)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(accent ? Color(red: 1.0, green: 0.46, blue: 0.44) : .white.opacity(0.86))
                }
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
            }
            .frame(width: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count == nil ? label : "\(label) \(count ?? 0)")
        .accessibilityAddTraits(.isButton)
    }
}

private struct ZohorViewMark: View {
    var body: some View {
        Canvas { context, size in
            let ink = Color.white.opacity(0.94)
            var eye = Path()
            eye.move(to: CGPoint(x: size.width * 0.08, y: size.height * 0.50))
            eye.addQuadCurve(
                to: CGPoint(x: size.width * 0.92, y: size.height * 0.50),
                control: CGPoint(x: size.width * 0.50, y: size.height * 0.08)
            )
            eye.addQuadCurve(
                to: CGPoint(x: size.width * 0.08, y: size.height * 0.50),
                control: CGPoint(x: size.width * 0.50, y: size.height * 0.92)
            )
            context.stroke(eye, with: .color(ink), lineWidth: 1.7)
            context.fill(
                Path(ellipseIn: CGRect(
                    x: size.width * 0.36,
                    y: size.height * 0.34,
                    width: size.width * 0.28,
                    height: size.height * 0.32
                )),
                with: .color(ink)
            )
        }
        .accessibilityHidden(true)
    }
}

private struct ZohorLikeMark: View {
    var active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let ember = Color(red: 0.96, green: 0.24, blue: 0.28)

    var body: some View {
        ZStack {
            if active {
                ZohorHeartShape()
                    .fill(ember.opacity(0.34))
                    .blur(radius: reduceMotion ? 0 : 7)
                    .scaleEffect(1.22)
            }
            ZohorHeartShape()
                .stroke(active ? ember : Color.white.opacity(0.94), lineWidth: 1.7)
            if active {
                ZohorHeartShape()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.46, blue: 0.42), Color(red: 0.78, green: 0.08, blue: 0.20)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                Ellipse()
                    .fill(Color.white.opacity(0.38))
                    .frame(width: 7, height: 4)
                    .offset(x: -4, y: -5)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ZohorHeartShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: w * 0.50, y: h * 0.90))
        path.addCurve(
            to: CGPoint(x: w * 0.08, y: h * 0.36),
            control1: CGPoint(x: w * 0.16, y: h * 0.70),
            control2: CGPoint(x: w * 0.00, y: h * 0.54)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.26),
            control1: CGPoint(x: w * 0.12, y: h * 0.10),
            control2: CGPoint(x: w * 0.36, y: h * 0.08)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.92, y: h * 0.36),
            control1: CGPoint(x: w * 0.64, y: h * 0.08),
            control2: CGPoint(x: w * 0.88, y: h * 0.10)
        )
        path.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.90),
            control1: CGPoint(x: w * 1.00, y: h * 0.54),
            control2: CGPoint(x: w * 0.84, y: h * 0.70)
        )
        path.closeSubpath()
        return path
    }
}

private struct ZohorCommentMark: View {
    var active: Bool

    var body: some View {
        Canvas { context, size in
            let ink = Color.white.opacity(0.94)
            let box = CGRect(x: size.width * 0.10, y: size.height * 0.08, width: size.width * 0.80, height: size.height * 0.62)
            var bubble = Path(roundedRect: box, cornerRadius: size.width * 0.30, style: .continuous)
            var tail = Path()
            tail.move(to: CGPoint(x: size.width * 0.30, y: size.height * 0.66))
            tail.addQuadCurve(
                to: CGPoint(x: size.width * 0.20, y: size.height * 0.92),
                control: CGPoint(x: size.width * 0.22, y: size.height * 0.76)
            )
            tail.addQuadCurve(
                to: CGPoint(x: size.width * 0.46, y: size.height * 0.68),
                control: CGPoint(x: size.width * 0.32, y: size.height * 0.86)
            )
            context.stroke(bubble, with: .color(ink), lineWidth: 1.7)
            context.stroke(tail, with: .color(ink), lineWidth: 1.7)

            let glow = active ? Color.white.opacity(0.96) : Color.white.opacity(0.52)
            let y = size.height * 0.38
            for x in [0.36, 0.50, 0.64] {
                context.fill(
                    Path(ellipseIn: CGRect(x: size.width * x - 2.1, y: y - 2.1, width: 4.2, height: 4.2)),
                    with: .color(glow)
                )
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ZohorShareMark: View {
    var body: some View {
        Canvas { context, size in
            let ink = Color.white.opacity(0.94)
            var wing = Path()
            wing.move(to: CGPoint(x: size.width * 0.16, y: size.height * 0.70))
            wing.addLine(to: CGPoint(x: size.width * 0.86, y: size.height * 0.16))
            wing.addLine(to: CGPoint(x: size.width * 0.54, y: size.height * 0.86))
            wing.closeSubpath()
            context.stroke(wing, with: .color(ink), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))

            var fold = Path()
            fold.move(to: CGPoint(x: size.width * 0.86, y: size.height * 0.16))
            fold.addLine(to: CGPoint(x: size.width * 0.42, y: size.height * 0.50))
            context.stroke(fold, with: .color(ink), style: StrokeStyle(lineWidth: 1.55, lineCap: .round))

            var trail = Path()
            trail.move(to: CGPoint(x: size.width * 0.18, y: size.height * 0.84))
            trail.addQuadCurve(
                to: CGPoint(x: size.width * 0.40, y: size.height * 0.72),
                control: CGPoint(x: size.width * 0.22, y: size.height * 0.70)
            )
            context.stroke(trail, with: .color(ink.opacity(0.55)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [2.2, 2.4]))
        }
        .accessibilityHidden(true)
    }
}

private struct ZohorChatMark: View {
    var body: some View {
        Canvas { context, size in
            let ink = Color.white.opacity(0.94)
            var bubble = Path(roundedRect: CGRect(
                x: size.width * 0.14,
                y: size.height * 0.16,
                width: size.width * 0.72,
                height: size.height * 0.50
            ), cornerRadius: 5.5)
            context.stroke(bubble, with: .color(ink), lineWidth: 1.7)
            var tail = Path()
            tail.move(to: CGPoint(x: size.width * 0.30, y: size.height * 0.64))
            tail.addLine(to: CGPoint(x: size.width * 0.22, y: size.height * 0.84))
            tail.addLine(to: CGPoint(x: size.width * 0.46, y: size.height * 0.64))
            context.stroke(tail, with: .color(ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            var line = Path()
            line.move(to: CGPoint(x: size.width * 0.28, y: size.height * 0.34))
            line.addLine(to: CGPoint(x: size.width * 0.70, y: size.height * 0.34))
            var line2 = Path()
            line2.move(to: CGPoint(x: size.width * 0.28, y: size.height * 0.48))
            line2.addLine(to: CGPoint(x: size.width * 0.58, y: size.height * 0.48))
            context.stroke(line, with: .color(ink.opacity(0.72)), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            context.stroke(line2, with: .color(ink.opacity(0.55)), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

private struct ZohorFollowMark: View {
    var active: Bool

    var body: some View {
        Canvas { context, size in
            let ink = Color.white.opacity(0.94)
            if active {
                var check = Path()
                check.move(to: CGPoint(x: size.width * 0.20, y: size.height * 0.52))
                check.addLine(to: CGPoint(x: size.width * 0.42, y: size.height * 0.74))
                check.addLine(to: CGPoint(x: size.width * 0.82, y: size.height * 0.26))
                context.stroke(check, with: .color(ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            } else {
                var vertical = Path()
                vertical.move(to: CGPoint(x: size.width * 0.50, y: size.height * 0.18))
                vertical.addLine(to: CGPoint(x: size.width * 0.50, y: size.height * 0.82))
                var horizontal = Path()
                horizontal.move(to: CGPoint(x: size.width * 0.18, y: size.height * 0.50))
                horizontal.addLine(to: CGPoint(x: size.width * 0.82, y: size.height * 0.50))
                context.stroke(vertical, with: .color(ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                context.stroke(horizontal, with: .color(ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ZohorDeleteMark: View {
    var body: some View {
        Canvas { context, size in
            let ink = Color.white.opacity(0.72)
            var body = Path(roundedRect: CGRect(x: size.width * 0.28, y: size.height * 0.30, width: size.width * 0.44, height: size.height * 0.52), cornerRadius: 2.4)
            context.stroke(body, with: .color(ink), lineWidth: 1.5)
            var lid = Path()
            lid.move(to: CGPoint(x: size.width * 0.22, y: size.height * 0.30))
            lid.addLine(to: CGPoint(x: size.width * 0.78, y: size.height * 0.30))
            context.stroke(lid, with: .color(ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            var handle = Path()
            handle.addArc(
                center: CGPoint(x: size.width * 0.50, y: size.height * 0.24),
                radius: size.width * 0.10,
                startAngle: .degrees(200),
                endAngle: .degrees(340),
                clockwise: false
            )
            context.stroke(handle, with: .color(ink), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

private struct MomentsPresenceRail: View {
    let name: String
    let avatar: URL?
    let onCapture: () -> Void
    let onKeep: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                Button(action: onCapture) {
                    VStack(spacing: 6) {
                        ZStack(alignment: .bottomLeading) {
                            PersonPhoto(url: avatar, name: name, size: 62, fill: Color.white.opacity(0.08), ink: .white)
                                .overlay { Circle().strokeBorder(.white, lineWidth: 1.6) }
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 18))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.black, .white)
                                .offset(x: -2, y: 2)
                        }
                        Text("لحظتك")
                            .font(ZohorFont.body(11))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("لحظتك")

                Button(action: onKeep) {
                    VStack(spacing: 6) {
                        ZStack {
                            Circle().stroke(ZohorTheme.gold, lineWidth: 1.6).frame(width: 62, height: 62)
                            Circle().stroke(ZohorTheme.gold.opacity(0.35), lineWidth: 6).frame(width: 48, height: 48)
                        }
                        Text("ختم")
                            .font(ZohorFont.body(11))
                            .foregroundStyle(ZohorTheme.gold)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("ختم")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .environment(\.layoutDirection, .rightToLeft)
    }
}

private struct MomentsCoverCopy: View {
    let scope: MomentsFeedScope

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(scope.emptyTitle)
    }
}

private struct MomentsCoverButton: View {
    var isBusy: Bool = false
    let action: () -> Void
    var onKeep: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 18) {
            if let onKeep {
                Button(action: onKeep) {
                    Text("لحظة")
                        .font(ZohorFont.title(16))
                        .foregroundStyle(ZohorTheme.gold)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .background {
                            Capsule().strokeBorder(ZohorTheme.gold, lineWidth: 1.2)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("لحظة")
                .accessibilityHint("تحفظ في الاستوديو")
            }

            Button(action: action) {
                ZStack {
                    Circle()
                        .fill(ZohorTheme.gold)
                    if isBusy {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 64, height: 64)
                .shadow(color: ZohorTheme.gold.opacity(0.35), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .accessibilityLabel(isBusy ? "جارٍ رفع اللحظة" : "التقاط لحظة")
            .accessibilityHint("مسار رفع اللحظة الحالي")
            .accessibilityAddTraits(.isButton)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }
}

private struct MomentsCommentPanel: View {
    let comments: [MomentComment]
    @Binding var text: String
    let submit: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if comments.isEmpty {
                Text("لا تعليقات بعد")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .trailing, spacing: 6) {
                        ForEach(comments) { comment in
                            Text(comment.text)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }

            HStack(spacing: 10) {
                Button("إرسال", action: submit)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                TextField("اكتب تعليقًا", text: $text)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }
}

struct MomentsPager: View {
    let moments: [Moment]
    @Binding var selectedId: String?

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(moments) { moment in
                    MomentStage(moment: moment, isActive: moment.id == (selectedId ?? moments.first?.id))
                        .containerRelativeFrame(.vertical)
                        .id(moment.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $selectedId)
    }
}

struct MomentStage: View {
    let moment: Moment
    var isActive: Bool = false

    private var arabicName: String {
        moment.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var handle: String {
        IdentityLabel.handle(moment.username)
    }

    private var tagLine: String {
        if !moment.hashtags.isEmpty {
            return MomentHashtag.format(moment.hashtags)
        }
        return ""
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.white.opacity(0.06)
            if moment.isVideo {
                MomentsVideoPlayer(url: moment.mediaUrl, isActive: isActive)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .allowsHitTesting(false)
            } else {
                MomentsPhoto(url: moment.mediaUrl, fills: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !handle.isEmpty {
                    Text(handle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .environment(\.layoutDirection, .leftToRight)
                        .accessibilityLabel("معرف المالك \(handle)")
                }
                if !tagLine.isEmpty {
                    Text(tagLine)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ZohorTheme.goldSoft)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        [arabicName, handle, tagLine].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

enum MomentDateStamp {
    private struct Line {
        let text: String
        let fontName: String
        let scale: CGFloat
        let color: UIColor
    }

    enum Look: String, CaseIterable, Identifiable {
        case circle
        case twin
        case band
        var id: String { rawValue }
        var title: String {
            switch self {
            case .circle: return "دائرة"
            case .twin: return "حلقتان"
            case .band: return "سطر"
            }
        }
    }

    struct Place {
        var nx: CGFloat = 0.5
        var ny: CGFloat = 0.22
        var scale: CGFloat = 1
        var rings: Int = 1
        var look: Look = .circle
    }

    static func apply(_ image: UIImage, place: Place = Place()) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { context in
            image.draw(in: CGRect(origin: .zero, size: image.size))
            drawCircle(on: image.size, context: context.cgContext, place: place)
        }
    }

    /// الشكل الافتراضي في لحظة: دائرة كاملة ذهبية، التاريخ أولًا بأميري.
    private static func drawCircle(on size: CGSize, context: CGContext, place: Place = Place()) {
        let gold = UIColor(red: 0.788, green: 0.659, blue: 0.298, alpha: 1)
        let cream = UIColor(red: 0.961, green: 0.902, blue: 0.784, alpha: 1)
        let copy = copy(for: Date())
        let specs = [
            Line(text: copy.gregorian, fontName: "Amiri-Regular", scale: 1, color: gold),
            Line(text: copy.day, fontName: "Tajawal-Medium", scale: 0.74, color: cream),
            Line(text: copy.hijri, fontName: "Amiri-Regular", scale: 0.63, color: cream),
            Line(text: copy.time, fontName: "Tajawal-Medium", scale: 0.56, color: gold),
        ]
        let side = min(size.width * 0.32, size.height * 0.36) * min(2.5, max(0.5, place.scale))
        let inner = side * 0.62
        var hero = side * 0.15
        var fonts = specs.map { face($0.fontName, hero * $0.scale) }
        for _ in 0..<8 {
            let widest = zip(specs, fonts).map { measure($0.0.text, font: $0.1).width }.max() ?? 0
            let height = fonts.reduce(CGFloat(0)) { $0 + $1.lineHeight } + hero * 0.18
            let fit = min(inner / max(widest, 1), inner / max(height, 1))
            if fit >= 0.98 { break }
            hero *= min(fit, 0.92)
            fonts = specs.map { face($0.fontName, hero * $0.scale) }
        }
        let gap = hero * 0.08
        let textHeight = fonts.reduce(CGFloat(0)) { $0 + $1.lineHeight } + gap * CGFloat(max(0, fonts.count - 1))
        let origin = CGPoint(
            x: size.width * place.nx - side / 2,
            y: size.height * place.ny - side / 2
        )
        let circle = CGRect(origin: origin, size: CGSize(width: side, height: side))
        let look: Look = place.look == .circle && place.rings > 1 ? .twin : place.look
        if look == .band {
            let band = CGRect(x: circle.minX, y: circle.midY - textHeight / 2 - 8, width: side, height: textHeight + 16)
            gold.setStroke()
            let line = UIBezierPath()
            line.move(to: CGPoint(x: band.minX + side * 0.12, y: band.maxY))
            line.addLine(to: CGPoint(x: band.maxX - side * 0.12, y: band.maxY))
            line.lineWidth = max(1.5, side * 0.012)
            line.stroke()
        } else if place.rings > 0 || look != .band {
            context.saveGState()
            context.setShadow(offset: .zero, blur: side * 0.045, color: gold.withAlphaComponent(0.55).cgColor)
            UIColor(red: 12 / 255, green: 10 / 255, blue: 8 / 255, alpha: 0.72).setFill()
            UIBezierPath(ovalIn: circle).fill()
            context.restoreGState()
            gold.setStroke()
            let ring = UIBezierPath(ovalIn: circle.insetBy(dx: side * 0.012, dy: side * 0.012))
            ring.lineWidth = max(2.5, side * 0.018)
            ring.stroke()
            if look == .twin || place.rings > 1 {
                let innerRing = UIBezierPath(ovalIn: circle.insetBy(dx: side * 0.07, dy: side * 0.07))
                innerRing.lineWidth = max(1.5, side * 0.01)
                innerRing.stroke()
            }
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        var y = circle.midY - textHeight / 2
        for (index, pair) in zip(specs, fonts).enumerated() {
            let rect = CGRect(x: circle.minX + side * 0.1, y: y, width: side * 0.8, height: pair.1.lineHeight + 1)
            (pair.0.text as NSString).draw(in: rect, withAttributes: [
                .font: pair.1,
                .foregroundColor: pair.0.color,
                .paragraphStyle: paragraph,
            ])
            y += pair.1.lineHeight
            if index < specs.count - 1 { y += gap }
        }
    }

    private static func face(_ name: String, _ size: CGFloat) -> UIFont {
        UIFont(name: name, size: max(10, size)) ?? .systemFont(ofSize: max(10, size), weight: .medium)
    }

    private static func measure(_ text: String, font: UIFont) -> CGSize {
        (text as NSString).size(withAttributes: [.font: font])
    }

    static func lines(_ date: Date) -> (day: String, gregorian: String, hijri: String, time: String) {
        copy(for: date)
    }

    private static func copy(for date: Date) -> (day: String, gregorian: String, hijri: String, time: String) {
        let locale = Locale(identifier: "ar_SA@numbers=latn")
        let day = DateFormatter()
        day.locale = locale
        day.dateFormat = "EEEE"
        let gregorian = DateFormatter()
        gregorian.locale = locale
        gregorian.calendar = Calendar(identifier: .gregorian)
        gregorian.dateFormat = "d MMMM"
        let hijri = DateFormatter()
        hijri.locale = locale
        hijri.calendar = Calendar(identifier: .islamicUmmAlQura)
        hijri.dateFormat = "d MMMM y"
        let time = DateFormatter()
        time.locale = locale
        time.dateFormat = "h:mm a"
        return (day.string(from: date), gregorian.string(from: date), hijri.string(from: date), time.string(from: date))
    }
}

private struct LahzaKeepFlow: View {
    let onClose: () -> Void
    var onPublish: (UIImage) -> Void = { _ in }

    @State private var preview: UIImage?
    @State private var notice: String?
    @State private var saving = false
    @State private var center = CGPoint(x: 0.5, y: 0.28)
    @State private var stampScale: CGFloat = 1
    @State private var pinchBase: CGFloat = 1
    @State private var look: MomentDateStamp.Look = .circle
    @State private var dragOrigin = CGPoint(x: 0.5, y: 0.28)
    @State private var soundURL: URL?
    @State private var soundName: String?
    @State private var pickingSound = false
    @State private var player: AVAudioPlayer?

    var body: some View {
        Group {
            if let preview {
                keepPreview(preview)
            } else {
                VStack(spacing: 0) {
                    if let notice {
                        Text(notice)
                            .font(ZohorFont.body(14))
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .padding(.top, 8)
                    }
                    MomentsCaptureStudio(
                        title: "لحظة",
                        onClose: onClose,
                        onImage: { image in
                            notice = nil
                            center = CGPoint(x: 0.5, y: 0.28)
                            dragOrigin = CGPoint(x: 0.5, y: 0.28)
                            stampScale = 1
                            pinchBase = 1
                            preview = image
                        },
                        onVideo: { _, _, _ in
                            notice = "اختر صورة. الصوت يُضاف بعدها من ملف."
                        }
                    )
                }
            }
        }
        .fileImporter(isPresented: $pickingSound, allowedContentTypes: [.audio, .mp3, .mpeg4Audio]) { result in
            guard case .success(let url) = result else { return }
            attachSound(url)
        }
        .onDisappear { player?.stop() }
    }

    private func keepPreview(_ image: UIImage) -> some View {
        VStack(spacing: 12) {
            HStack {
                Button("رجوع") {
                    player?.stop()
                    preview = nil
                }
                .font(ZohorFont.body(15))
                .foregroundStyle(.white.opacity(0.78))
                .disabled(saving)
                Spacer()
                Text("لحظة")
                    .font(ZohorFont.title(20))
                    .foregroundStyle(.white)
                Spacer()
                Button("إغلاق", action: {
                    player?.stop()
                    onClose()
                })
                .font(ZohorFont.body(15))
                .foregroundStyle(.white.opacity(0.78))
                .disabled(saving)
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .overlay {
                    GeometryReader { geo in
                        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                            let beat = timeline.date.timeIntervalSinceReferenceDate
                            let breathe = 1 + sin(beat * 2.1) * 0.045
                            let ripple = (beat.truncatingRemainder(dividingBy: 1.5)) / 1.5
                            let side = min(geo.size.width * 0.32, geo.size.height * 0.36) * stampScale
                            ZStack {
                                if soundURL != nil {
                                    Circle()
                                        .stroke(Color(red: 0.788, green: 0.659, blue: 0.298).opacity(1 - ripple), lineWidth: 2)
                                        .frame(width: side, height: side)
                                        .scaleEffect(1.05 + ripple * 0.38)
                                }
                                LahzaStampFace(date: timeline.date, look: look)
                                    .frame(width: side, height: side)
                                    .scaleEffect(breathe)
                            }
                            .position(fittedStampPoint(in: geo.size, image: image.size))
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        let fitted = fittedImageRect(in: geo.size, image: image.size)
                                        let origin = CGPoint(
                                            x: fitted.minX + dragOrigin.x * fitted.width,
                                            y: fitted.minY + dragOrigin.y * fitted.height
                                        )
                                        let point = CGPoint(
                                            x: origin.x + value.translation.width,
                                            y: origin.y + value.translation.height
                                        )
                                        center = imagePoint(point, in: fitted)
                                    }
                                    .onEnded { _ in dragOrigin = center }
                            )
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .onChanged { value in
                                        stampScale = min(2.5, max(0.5, pinchBase * value))
                                    }
                                    .onEnded { _ in pinchBase = stampScale }
                            )
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 20)

            HStack(spacing: 14) {
                ForEach(MomentDateStamp.Look.allCases) { item in
                    Button {
                        look = item
                    } label: {
                        VStack(spacing: 6) {
                            LahzaStampFace(date: .now, look: item)
                                .frame(width: 54, height: 54)
                            Text(item.title)
                                .font(ZohorFont.body(11))
                                .foregroundStyle(look == item ? ZohorTheme.gold : .white.opacity(0.45))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(look == item ? .isSelected : [])
                }
                Button { pickingSound = true } label: {
                    VStack(spacing: 6) {
                        Image(systemName: soundURL == nil ? "waveform" : "waveform.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(ZohorTheme.gold)
                            .frame(width: 54, height: 54)
                        Text(soundURL == nil ? "صوت" : "صوت")
                            .font(ZohorFont.body(11))
                            .foregroundStyle(ZohorTheme.gold)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("صوت")
            }

            if let notice {
                Text(notice)
                    .font(ZohorFont.body(14))
                    .foregroundStyle(.white.opacity(0.82))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            Button(action: { publishStamp(image) }) {
                Text(saving ? "جارٍ النشر" : "نشر القصة")
                    .font(ZohorFont.title(17))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(ZohorTheme.gold, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(saving)
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
        .lahzaBackSwipe(edgeOnly: true) {
            player?.stop()
            onClose()
        }
    }

    private func attachSound(_ url: URL) {
        let allowed = url.startAccessingSecurityScopedResource()
        defer { if allowed { url.stopAccessingSecurityScopedResource() } }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("lahza-sound-\(UUID().uuidString).\(url.pathExtension)")
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
            soundURL = dest
            soundName = url.deletingPathExtension().lastPathComponent
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            player?.stop()
            player = try AVAudioPlayer(contentsOf: dest)
            player?.numberOfLoops = -1
            player?.play()
            notice = nil
        } catch {
            notice = "تعذر تشغيل ملف الصوت."
        }
    }

    private func fittedImageRect(in view: CGSize, image: CGSize) -> CGRect {
        let imageSize = CGSize(width: max(image.width, 1), height: max(image.height, 1))
        let scale = min(view.width / imageSize.width, view.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(x: (view.width - width) / 2, y: (view.height - height) / 2, width: width, height: height)
    }

    private func fittedStampPoint(in view: CGSize, image: CGSize) -> CGPoint {
        let fitted = fittedImageRect(in: view, image: image)
        return CGPoint(x: fitted.minX + center.x * fitted.width, y: fitted.minY + center.y * fitted.height)
    }

    private func imagePoint(_ point: CGPoint, in fitted: CGRect) -> CGPoint {
        let x = (point.x - fitted.minX) / max(fitted.width, 1)
        let y = (point.y - fitted.minY) / max(fitted.height, 1)
        return CGPoint(x: min(0.9, max(0.1, x)), y: min(0.9, max(0.1, y)))
    }

    private func publishStamp(_ image: UIImage) {
        saving = true
        notice = nil
        let place = MomentDateStamp.Place(nx: center.x, ny: center.y, scale: stampScale, rings: look == .twin ? 2 : 1, look: look)
        let stamped = MomentDateStamp.apply(image, place: place)
        onPublish(stamped)
        saving = false
        let audio = soundURL
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            let allowed = status == .authorized || status == .limited
            guard allowed else {
                Task { @MainActor in
                    saving = false
                    notice = "يلزم السماح بحفظ الصور في الاستوديو."
                }
                return
            }
            if let audio {
                Task {
                    do {
                        let video = try await LahzaSoundMovie.write(image: stamped, audio: audio)
                        PHPhotoLibrary.shared().performChanges {
                            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: video)
                        } completionHandler: { saved, _ in
                            Task { @MainActor in
                                saving = false
                                notice = saved
                                    ? "انحفظت في الاستوديو مع الصوت."
                                    : "تعذر حفظ الفيديو في الاستوديو."
                            }
                        }
                    } catch {
                        Task { @MainActor in
                            saving = false
                            notice = "تعذر ضم الصوت. الصورة ما انحفظت."
                        }
                    }
                }
            } else {
                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: stamped)
                } completionHandler: { saved, _ in
                    Task { @MainActor in
                        saving = false
                        notice = saved
                            ? "انحفظت في الاستوديو."
                            : "تعذر الحفظ في الاستوديو."
                    }
                }
            }
        }
    }
}

private struct LahzaStampFace: View {
    let date: Date
    var look: MomentDateStamp.Look = .circle

    private var gold: Color { Color(red: 0.788, green: 0.659, blue: 0.298) }
    private var cream: Color { Color(red: 0.961, green: 0.902, blue: 0.784) }

    var body: some View {
        let copy = MomentDateStamp.lines(date)
        ZStack {
            if look == .band {
                VStack {
                    Spacer()
                    Rectangle().fill(gold).frame(height: 1.5).padding(.horizontal, 8)
                }
            } else {
                Circle().fill(Color(red: 12 / 255, green: 10 / 255, blue: 8 / 255).opacity(0.72))
                Circle().strokeBorder(gold, lineWidth: look == .twin ? 3 : 3.5)
                if look == .twin {
                    Circle().strokeBorder(gold.opacity(0.85), lineWidth: 1.5).padding(10)
                }
            }
            VStack(spacing: 2) {
                Text(copy.gregorian)
                    .font(.custom("Amiri-Regular", size: 22))
                    .foregroundStyle(gold)
                Text(copy.day)
                    .font(.custom("Tajawal-Medium", size: 16))
                    .foregroundStyle(cream)
                Text(copy.hijri)
                    .font(.custom("Amiri-Regular", size: 14))
                    .foregroundStyle(cream)
                Text(copy.time)
                    .font(.custom("Tajawal-Medium", size: 13))
                    .foregroundStyle(gold)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.35)
            .padding(.horizontal, 8)
        }
    }
}

private enum LahzaSoundMovie {
    static func write(image: UIImage, audio: URL) async throws -> URL {
        let asset = AVURLAsset(url: audio)
        let duration = try await asset.load(.duration)
        let seconds = max(1, min(CMTimeGetSeconds(duration), 20))
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw NSError(domain: "LahzaSound", code: 1)
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("lahza-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        var width = 1080
        var height = Int((CGFloat(width) * image.size.height / max(image.size.width, 1)).rounded())
        if height % 2 != 0 { height += 1 }
        if height > 1920 {
            height = 1920
            width = Int((CGFloat(height) * image.size.width / max(image.size.height, 1)).rounded())
            if width % 2 != 0 { width += 1 }
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(readerOutput)
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        audioInput.expectsMediaDataInRealTime = false
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw NSError(domain: "LahzaSound", code: 2)
        }
        writer.add(videoInput)
        writer.add(audioInput)
        guard let buffer = pixelBuffer(from: image, width: width, height: height) else {
            throw NSError(domain: "LahzaSound", code: 3)
        }
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "LahzaSound", code: 4) }
        let end = CMTime(seconds: seconds, preferredTimescale: 600)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var time = CMTime.zero
                let step = CMTime(seconds: 0.5, preferredTimescale: 600)
                while time < end {
                    if !waitUntilReady(videoInput) { break }
                    if !adaptor.append(buffer, withPresentationTime: time) { break }
                    time = time + step
                }
                videoInput.markAsFinished()
                while let sample = readerOutput.copyNextSampleBuffer() {
                    let when = CMSampleBufferGetPresentationTimeStamp(sample)
                    if when > end { break }
                    if !waitUntilReady(audioInput) { break }
                    if !audioInput.append(sample) { break }
                }
                audioInput.markAsFinished()
                writer.finishWriting {
                    if writer.status == .completed {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: writer.error ?? NSError(domain: "LahzaSound", code: 5))
                    }
                }
            }
        }
        return output
    }

    private static func waitUntilReady(_ input: AVAssetWriterInput) -> Bool {
        var spins = 0
        while !input.isReadyForMoreMediaData {
            if spins > 400 { return false }
            spins += 1
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    private static func pixelBuffer(from image: UIImage, width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, attrs, &buffer)
        guard let buffer, let cgImage = image.cgImage else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}

private enum MomentsCaptureMode: String, CaseIterable, Identifiable {
    case camera
    case studio

    var id: String { rawValue }

    var title: String {
        switch self {
        case .camera: return "التقاط"
        case .studio: return "الاستوديو"
        }
    }
}

struct MomentPublishSheet: View {
    @Binding var options: MomentPublishOptions
    let people: [FollowPerson]
    var isBusy: Bool = false
    let onCancel: () -> Void
    let onTogglePerson: (String) -> Void
    let onSelectAll: () -> Void
    let onPublish: () -> Void

    @State private var tagDraft = ""
    @FocusState private var tagFocused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 16) {
            HStack {
                Button("إلغاء", action: onCancel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .disabled(isBusy)
                Spacer()
                Text("خيارات النشر")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
            }

            hashtagComposer

            Text("يمكن اختيار أكثر من وجهة معًا.")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.62))
                .frame(maxWidth: .infinity, alignment: .trailing)

            VStack(spacing: 8) {
                publishToggle("عام", hint: "تظهر للجميع في اللحظات", isOn: $options.isPublic)
                publishToggle("خاص", hint: "تظهر لك فقط", isOn: $options.isPrivate)
                publishToggle("نشر في الخريطة", hint: "تظهر كلقطة في موقعك", isOn: $options.onMap)
            }

            VStack(alignment: .trailing, spacing: 8) {
                HStack {
                    if !people.isEmpty {
                        Button(options.audienceIds.count == people.count ? "إلغاء الكل" : "تحديد الكل", action: onSelectAll)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    Spacer()
                    Text("من نتابعهم")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
                Text("لا تظهر إلا لمن تحدده هنا.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .trailing)

                if people.isEmpty {
                    Text("لا تتابع أحدًا بعد.")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.vertical, 8)
                } else {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 8) {
                            ForEach(people) { person in
                                Button {
                                    onTogglePerson(person.id)
                                } label: {
                                    HStack {
                                        Image(systemName: options.audienceIds.contains(person.id) ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(options.audienceIds.contains(person.id) ? ZohorTheme.goldSoft : .white.opacity(0.45))
                                        Spacer()
                                        IdentityName(
                                            displayName: person.displayName,
                                            username: person.username,
                                            fallback: "حساب",
                                            nameFont: .subheadline.weight(.semibold),
                                            nameColor: .white,
                                            handleColor: .white.opacity(0.55)
                                        )
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            Button(action: publishNow) {
                HStack(spacing: 8) {
                    Text(isBusy ? "جارٍ النشر" : "نشر")
                        .font(.body.weight(.semibold))
                    if isBusy {
                        ProgressView().tint(.white)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
            }
            .buttonStyle(.plain)
            .disabled(isBusy || !options.hasDestination)
            .foregroundStyle(.white)
            .background(
                options.hasDestination ? Color.red : Color.white.opacity(0.18),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .accessibilityLabel(isBusy ? "جارٍ النشر" : "نشر")
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .lahzaBackSwipe(perform: onCancel)
    }

    private var canAddMore: Bool {
        options.hashtags.count < MomentHashtag.maxCount
    }

    private var hashtagComposer: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Text("الهاشتاق")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text("اختياري. أضف حتى \(MomentHashtag.maxCount) وسوم.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .trailing)

            if !options.hashtags.isEmpty {
                FlowHashtagChips(tags: options.hashtags) { tag in
                    options.hashtags.removeAll { $0 == tag }
                }
                .disabled(isBusy)
            }

            HStack(spacing: 8) {
                Button("إضافة", action: addDraftTag)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(canAddMore && !tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .white : .white.opacity(0.35))
                    .disabled(isBusy || !canAddMore)

                TextField("#سفر", text: $tagDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($tagFocused)
                    .submitLabel(.done)
                    .onSubmit(addDraftTag)
                    .onChange(of: tagDraft) { _, next in
                        tagDraft = MomentHashtag.absorb(next, into: &options.hashtags)
                    }
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.white)
                    .disabled(isBusy || !canAddMore)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .contain)
        }
    }

    private func addDraftTag() {
        MomentHashtag.commit(tagDraft, into: &options.hashtags)
        tagDraft = ""
    }

    private func publishNow() {
        addDraftTag()
        tagFocused = false
        onPublish()
    }

    private func publishToggle(_ title: String, hint: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: isOn.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(isOn.wrappedValue ? ZohorTheme.goldSoft : .white.opacity(0.4))
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? [.isSelected] : [])
        .accessibilityLabel(title)
    }
}

private struct FlowHashtagChips: View {
    let tags: [String]
    let onRemove: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tags, id: \.self) { tag in
                    Button {
                        onRemove(tag)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                            Text("#\(tag)")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(ZohorTheme.goldSoft)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("حذف وسم \(tag)")
                }
            }
        }
    }
}

struct MomentsCaptureStudio: View {
    var title: String = "التقاط لحظة"
    let onClose: () -> Void
    let onImage: (UIImage) -> Void
    let onVideo: (Data, String, String) -> Void

    @StateObject private var camera = MomentsCameraController()
    @StateObject private var library = MomentsStudioLibrary()
    @State private var mode: MomentsCaptureMode = .camera

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack {
                Text(title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                Button("إغلاق", action: onClose)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.78))
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)

            HStack(spacing: 0) {
                ForEach(MomentsCaptureMode.allCases) { item in
                    Button {
                        mode = item
                    } label: {
                        VStack(spacing: 7) {
                            Text(item.title)
                                .font(.subheadline.weight(mode == item ? .semibold : .regular))
                                .foregroundStyle(.white.opacity(mode == item ? 1 : 0.42))
                            Capsule()
                                .fill(mode == item ? Color.white : Color.clear)
                                .frame(width: 22, height: 2)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(mode == item ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 10)

            Group {
                if mode == .camera {
                    cameraPane
                } else {
                    studioPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .onAppear {
            camera.start()
            library.load()
        }
        .onDisappear {
            camera.stop()
        }
    }

    private var cameraPane: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                if camera.isReady {
                    MomentsCameraPreview(session: camera.session)
                } else {
                    Text(camera.errorMessage ?? "جهّز الكاميرا")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.62))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            HStack(spacing: 28) {
                Button(action: camera.flip) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(!camera.isReady)
                .accessibilityLabel("قلب الكاميرا")

                Button {
                    camera.capture(onImage)
                } label: {
                    Circle()
                        .strokeBorder(Color.white, lineWidth: 3)
                        .frame(width: 72, height: 72)
                        .overlay(Circle().fill(Color.white).padding(8))
                }
                .buttonStyle(.plain)
                .disabled(!camera.isReady)
                .accessibilityLabel("التقاط")

                Color.clear.frame(width: 44, height: 44)
            }
        }
    }

    private var studioPane: some View {
        Group {
            if library.denied {
                Text("يلزم السماح للصور حتى ترفع من الاستوديو.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if library.assets.isEmpty {
                Text("لا صور أو فيديو في الاستوديو.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        ForEach(library.assets, id: \.localIdentifier) { asset in
                            Button {
                                library.pick(asset, onImage: onImage, onVideo: onVideo)
                            } label: {
                                MomentsStudioThumb(asset: asset)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .lahzaBackSwipe(perform: onClose)
    }
}

@MainActor
final class MomentsCameraController: NSObject, ObservableObject {
    let session = AVCaptureSession()
    @Published var isReady = false
    @Published var errorMessage: String?

    private let output = AVCapturePhotoOutput()
    private var currentInput: AVCaptureDeviceInput?
    private var onPhoto: ((UIImage) -> Void)?
    private var position: AVCaptureDevice.Position = .back

    func start() {
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else {
                errorMessage = "يلزم السماح للكاميرا."
                return
            }
            configure(position: position)
        }
    }

    func stop() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.stopRunning()
        }
        isReady = false
    }

    func flip() {
        position = position == .back ? .front : .back
        configure(position: position)
    }

    func capture(_ done: @escaping (UIImage) -> Void) {
        onPhoto = done
        output.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
    }

    private func configure(position: AVCaptureDevice.Position) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            self.session.inputs.forEach { self.session.removeInput($0) }
            self.session.outputs.forEach { self.session.removeOutput($0) }
            self.session.sessionPreset = .photo
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device)
            else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.errorMessage = "الكاميرا غير متاحة."
                    self.isReady = false
                }
                return
            }
            if self.session.canAddInput(input) {
                self.session.addInput(input)
                self.currentInput = input
            }
            if self.session.canAddOutput(self.output) {
                self.session.addOutput(self.output)
            }
            self.session.commitConfiguration()
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.errorMessage = nil
                self.isReady = true
            }
        }
    }
}

extension MomentsCameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard error == nil, let data = photo.fileDataRepresentation(), let image = UIImage(data: data) else { return }
        Task { @MainActor in
            self.onPhoto?(image)
        }
    }
}

private struct MomentsCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> MomentsPreviewView {
        let view = MomentsPreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: MomentsPreviewView, context: Context) {
        uiView.previewLayer.session = session
    }
}

private final class MomentsPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

@MainActor
final class MomentsStudioLibrary: ObservableObject {
    @Published var assets: [PHAsset] = []
    @Published var denied = false

    func load() {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current == .authorized || current == .limited {
            fetch()
            return
        }
        if current == .denied || current == .restricted {
            denied = true
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            Task { @MainActor in
                if status == .authorized || status == .limited {
                    self.fetch()
                } else {
                    self.denied = true
                }
            }
        }
    }

    func pick(_ asset: PHAsset, onImage: @escaping (UIImage) -> Void, onVideo: @escaping (Data, String, String) -> Void) {
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard let urlAsset = avAsset as? AVURLAsset, let data = try? Data(contentsOf: urlAsset.url) else { return }
                let ext = urlAsset.url.pathExtension.lowercased()
                let mime = ext == "mov" ? "video/quicktime" : "video/mp4"
                Task { @MainActor in
                    onVideo(data, "moment.\(ext.isEmpty ? "mp4" : ext)", mime)
                }
            }
            return
        }
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
            if let info, (info[PHImageResultIsDegradedKey] as? Bool) == true { return }
            if let info, (info[PHImageCancelledKey] as? Bool) == true { return }
            guard let data, let image = UIImage(data: data) else { return }
            Task { @MainActor in
                onImage(image)
            }
        }
    }

    private func fetch() {
        denied = false
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 90
        let result = PHAsset.fetchAssets(with: options)
        var next: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video {
                next.append(asset)
            }
        }
        assets = next
    }
}

private struct MomentsStudioThumb: View {
    let asset: PHAsset
    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.white.opacity(0.06)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
            if asset.mediaType == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .frame(minHeight: 108)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task { load() }
    }

    private func load() {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 240, height: 240),
            contentMode: .aspectFill,
            options: options
        ) { result, _ in
            image = result
        }
    }
}

struct MomentsPhoto: View {
    let url: URL
    var fills: Bool = true

    var body: some View {
        Color.clear
            .overlay {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: fills ? .fill : .fit)
                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    case .failure:
                        Color.white.opacity(0.08)
                    default:
                        Color.white.opacity(0.06)
                    }
                }
            }
            .clipped()
    }
}

struct MomentsVideoPlayer: UIViewRepresentable {
    let url: URL
    var isActive: Bool

    func makeUIView(context: Context) -> MomentsPlayerView {
        let view = MomentsPlayerView()
        view.playerLayer.videoGravity = .resizeAspectFill
        view.setURL(url)
        return view
    }

    func updateUIView(_ uiView: MomentsPlayerView, context: Context) {
        if uiView.currentURL != url {
            uiView.setURL(url)
        }
        if isActive {
            uiView.play()
        } else {
            uiView.pause()
        }
    }
}

final class MomentsPlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private(set) var currentURL: URL?
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?

    func setURL(_ url: URL) {
        currentURL = url
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        let item = AVPlayerItem(url: url)
        let next = AVPlayer(playerItem: item)
        next.isMuted = false
        playerLayer.player = next
        player = next
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak next] _ in
            next?.seek(to: .zero)
            next?.play()
        }
    }

    func play() {
        player?.play()
    }

    func pause() {
        player?.pause()
    }

    deinit {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }
}

struct StoriesHome: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = MomentsFeedViewModel()
    @State private var opened = false

    var body: some View {
        ZStack {
            ZohorDusk()
            if opened, case .populated(let moments) = model.phase {
                VStack(spacing: 0) {
                    RoomBackBar(title: "القصص") { closeStory() }
                    ZStack(alignment: .bottom) {
                        MomentsPager(moments: moments, selectedId: $model.selectedMomentId)
                        VStack(spacing: 8) {
                            HStack {
                                Spacer(minLength: 0)
                                storyActions
                            }
                            if let message = model.captureMessage, !message.isEmpty {
                                Text(message)
                                    .font(ZohorFont.body(13))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            if model.commentOpen {
                                MomentsCommentPanel(
                                    comments: model.engagement.comments,
                                    text: $model.commentDraft,
                                    submit: { model.submitComment(asCreator: model.isOwner(appState.session?.userId), using: appState.apiClient) }
                                )
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .background(Color.black.opacity(model.commentOpen ? 0.45 : 0))
                    }
                }
                .lahzaBackSwipe { closeStory() }
                .onAppear {
                    appState.storyOpen = true
                    Task { await model.refreshEngagement(using: appState.apiClient) }
                }
                .onChange(of: model.selectedMomentId) { _, _ in
                    Task { await model.refreshEngagement(using: appState.apiClient) }
                }
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Button { appState.showAccount = true } label: {
                            PersonPhoto(
                                url: appState.profile?.avatarUrl,
                                name: appState.profile?.displayName ?? "",
                                size: 36,
                                fill: Color.white.opacity(0.08),
                                ink: .white
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("حسابي")
                        Spacer()
                        Text("قصصي")
                            .font(ZohorFont.title(20))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 12)

                    VStack(spacing: 0) {
                        storyDoor(.everyone, title: "للجميع", hint: "اضغط لإضافة قصة", symbol: "globe")
                        storyDoor(.friends, title: "للأصدقاء", hint: "اضغط لإضافة قصة", symbol: "person.2")
                    }
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.horizontal, 16)

                    switch model.phase {
                    case .populated(let moments):
                        ScrollView(showsIndicators: false) {
                            VStack(alignment: .trailing, spacing: 14) {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 16) {
                                        ForEach(storyPeople(moments)) { person in
                                            Button {
                                                model.selectedMomentId = person.firstMomentId
                                                opened = true
                                            } label: {
                                                VStack(spacing: 6) {
                                                    PersonPhoto(url: person.avatar, name: person.name, size: 64, fill: Color.white.opacity(0.08), ink: .white)
                                                        .overlay {
                                                            Circle().strokeBorder(ZohorTheme.gold, lineWidth: 2)
                                                        }
                                                    Text(person.name)
                                                        .font(ZohorFont.body(11))
                                                        .foregroundStyle(.white.opacity(0.88))
                                                        .lineLimit(1)
                                                        .frame(width: 72)
                                                }
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(person.name)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.top, 16)
                                }
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                                    ForEach(moments) { moment in
                                        Button {
                                            model.selectedMomentId = moment.id
                                            opened = true
                                        } label: {
                                            MomentsPhoto(url: moment.mediaUrl)
                                                .frame(height: 220)
                                                .frame(maxWidth: .infinity)
                                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                                .overlay(alignment: .bottomTrailing) {
                                                    Text(moment.shownName)
                                                        .font(ZohorFont.body(12))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(1)
                                                        .padding(.horizontal, 8)
                                                        .padding(.vertical, 4)
                                                        .background(Color.black.opacity(0.45), in: Capsule())
                                                        .padding(8)
                                                }
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(moment.shownName)
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                            .padding(.bottom, 16)
                        }
                    default:
                        VStack(spacing: 14) {
                            Spacer()
                            Image(systemName: "person.2")
                                .font(.system(size: 28, weight: .regular))
                                .foregroundStyle(.white.opacity(0.7))
                                .frame(width: 92, height: 92)
                                .background(Color.white.opacity(0.06), in: Circle())
                            Text("لا توجد قصص")
                                .font(ZohorFont.title(20))
                                .foregroundStyle(.white)
                            Button {
                                Task { await model.load(using: appState.apiClient, userId: appState.session?.userId) }
                            } label: {
                                Text("تحديث")
                                    .font(ZohorFont.body(15))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 22)
                                    .frame(height: 36)
                                    .background(ZohorTheme.gold, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            Spacer()
                        }
                    }
                }
            }
        }
        .task {
            await model.load(using: appState.apiClient, userId: appState.session?.userId)
        }
        .onAppear {
            Task { await model.load(using: appState.apiClient, userId: appState.session?.userId) }
        }
        .onDisappear { appState.storyOpen = false }
    }

    private func closeStory() {
        opened = false
        model.commentOpen = false
        appState.storyOpen = false
    }

    private var storyActions: some View {
        MomentsSideActions(
            ownerName: model.selectedMoment?.shownName ?? "",
            ownerAvatar: model.selectedMoment?.avatarUrl,
            views: model.selectedMoment?.views ?? 0,
            liked: model.engagement.liked,
            likes: model.engagement.likes,
            comments: model.engagement.comments.count,
            isOwner: model.isOwner(appState.session?.userId),
            canFollow: model.canFollow(appState.session?.userId),
            canMessage: model.canFollow(appState.session?.userId),
            following: model.isFollowingSelected(appState.followingIds),
            enabled: model.selectedMoment != nil,
            onOpenAccount: { appState.showAccount = true },
            onLike: { model.toggleLike(using: appState.apiClient) },
            onComment: { model.commentOpen.toggle() },
            onShare: {},
            onMessage: {
                if let moment = model.selectedMoment {
                    appState.openChat(userId: moment.userId, username: moment.username)
                }
            },
            onFollow: {
                if let userId = model.selectedMoment?.userId {
                    Task { await appState.toggleFollow(userId) }
                }
            },
            onDelete: {
                Task {
                    await model.deleteSelected(using: appState.apiClient)
                    if model.selectedMoment == nil { closeStory() }
                }
            }
        )
    }

    private struct StoryPerson: Identifiable {
        let id: String
        let name: String
        let avatar: URL?
        let firstMomentId: String
    }

    private func storyPeople(_ moments: [Moment]) -> [StoryPerson] {
        var seen: Set<String> = []
        var people: [StoryPerson] = []
        for moment in moments {
            let key = moment.userId.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = key.isEmpty ? moment.username : key
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            people.append(StoryPerson(id: id, name: moment.shownName, avatar: moment.avatarUrl, firstMomentId: moment.id))
        }
        return people
    }

    private func storyDoor(_ door: StoryDoor, title: String, hint: String, symbol: String) -> some View {
        Button {
            appState.storyDoor = door
            appState.selectedTab = .camera
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.35))
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(title)
                        .font(ZohorFont.body(16))
                        .foregroundStyle(.white)
                    Text(hint)
                        .font(ZohorFont.body(12))
                        .foregroundStyle(.white.opacity(0.45))
                }
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(ZohorTheme.gold)
                    .frame(width: 36, height: 36)
                    .background(ZohorTheme.gold.opacity(0.16), in: Circle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct CameraRoom: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = MomentsFeedViewModel()
    @StateObject private var locator = DeviceLocator()
    @State private var showStamp = false

    var body: some View {
        ZStack {
            ZohorDusk()
            if showStamp {
                LahzaKeepFlow(onClose: { showStamp = false }, onPublish: { image in
                    showStamp = false
                    openPublish(.image(image))
                    Task { await model.confirmPublish(using: appState.apiClient) }
                })
            } else if model.draft != nil {
                MomentPublishSheet(
                    options: $model.publish,
                    people: model.followingPeople,
                    isBusy: model.isCapturing,
                    onCancel: { model.cancelPublish() },
                    onTogglePerson: { id in
                        if model.publish.audienceIds.contains(id) {
                            model.publish.audienceIds.remove(id)
                        } else {
                            model.publish.audienceIds.insert(id)
                        }
                    },
                    onSelectAll: {
                        let ids = Set(model.followingPeople.map(\.id))
                        model.publish.audienceIds = model.publish.audienceIds == ids ? [] : ids
                    },
                    onPublish: {
                        Task {
                            locator.prepare()
                            var lat: Double?
                            var lng: Double?
                            if model.publish.onMap, let point = await locator.current() {
                                lat = point.latitude
                                lng = point.longitude
                            }
                            await model.confirmPublish(using: appState.apiClient, latitude: lat, longitude: lng)
                        }
                    }
                )
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        cameraExit("الخريطة", kind: .map) { appState.selectedTab = .map }
                        cameraExit("البث", kind: .live) { appState.selectedTab = .live }
                        cameraExit("ختم", kind: .stamp) { showStamp = true }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                    MomentsCaptureStudio(
                        title: "الكاميرا",
                        onClose: { appState.selectedTab = .stories },
                        onImage: { image in
                            openPublish(.image(image))
                        },
                        onVideo: { data, name, mime in
                            openPublish(.video(data, name, mime))
                        }
                    )
                }
            }
        }
        .task { await model.loadFollowingPeople(using: appState.apiClient) }
    }

    private func openPublish(_ draft: MomentPublishDraft) {
        model.beginPublish(draft)
        if appState.storyDoor == .friends {
            model.publish.isPublic = false
            model.publish.isPrivate = true
        }
        Task { await model.loadFollowingPeople(using: appState.apiClient) }
    }

    private func cameraExit(_ title: String, kind: CameraToolMark.Kind, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.05))
                    Circle()
                        .strokeBorder(ZohorTheme.gold.opacity(0.72), lineWidth: 1.25)
                    CameraToolMark(kind: kind)
                        .frame(width: 26, height: 26)
                        .foregroundStyle(ZohorTheme.gold)
                }
                .frame(width: 54, height: 54)
                Text(title)
                    .font(ZohorFont.body(12))
                    .foregroundStyle(.white.opacity(0.92))
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private struct CameraToolMark: View {
    enum Kind { case map, live, stamp }
    var kind: Kind

    var body: some View {
        Canvas { context, size in
            let stroke = StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
            switch kind {
            case .map:
                pin(in: context, size: size, stroke: stroke)
            case .live:
                live(in: context, size: size, stroke: stroke)
            case .stamp:
                stamp(in: context, size: size, stroke: stroke)
            }
        }
    }

    private func pin(in context: GraphicsContext, size: CGSize, stroke: StrokeStyle) {
        let w = size.width
        let h = size.height
        var body = Path()
        body.move(to: CGPoint(x: w * 0.5, y: h * 0.96))
        body.addCurve(
            to: CGPoint(x: w * 0.5, y: h * 0.08),
            control1: CGPoint(x: w * 0.02, y: h * 0.62),
            control2: CGPoint(x: w * 0.08, y: h * 0.08)
        )
        body.addCurve(
            to: CGPoint(x: w * 0.5, y: h * 0.96),
            control1: CGPoint(x: w * 0.92, y: h * 0.08),
            control2: CGPoint(x: w * 0.98, y: h * 0.62)
        )
        context.stroke(body, with: .foreground, style: stroke)
        let hole = w * 0.13
        let center = CGPoint(x: w * 0.5, y: h * 0.36)
        context.stroke(
            Path(ellipseIn: CGRect(x: center.x - hole, y: center.y - hole, width: hole * 2, height: hole * 2)),
            with: .foreground,
            style: stroke
        )
    }

    private func live(in context: GraphicsContext, size: CGSize, stroke: StrokeStyle) {
        let w = size.width
        let h = size.height
        let body = CGRect(x: w * 0.04, y: h * 0.30, width: w * 0.58, height: h * 0.42)
        context.stroke(Path(roundedRect: body, cornerRadius: 2.2), with: .foreground, style: stroke)
        var lens = Path()
        lens.move(to: CGPoint(x: w * 0.66, y: h * 0.40))
        lens.addLine(to: CGPoint(x: w * 0.96, y: h * 0.26))
        lens.addLine(to: CGPoint(x: w * 0.96, y: h * 0.76))
        lens.addLine(to: CGPoint(x: w * 0.66, y: h * 0.62))
        lens.closeSubpath()
        context.stroke(lens, with: .foreground, style: stroke)
    }

    private func stamp(in context: GraphicsContext, size: CGSize, stroke: StrokeStyle) {
        let side = min(size.width, size.height)
        let outer = CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
        context.stroke(Path(ellipseIn: outer.insetBy(dx: 1, dy: 1)), with: .foreground, style: stroke)
        context.stroke(Path(ellipseIn: outer.insetBy(dx: side * 0.18, dy: side * 0.18)), with: .foreground, style: stroke)
        let midY = size.height * 0.50
        var lines = Path()
        lines.move(to: CGPoint(x: size.width * 0.36, y: midY - 2.2))
        lines.addLine(to: CGPoint(x: size.width * 0.64, y: midY - 2.2))
        lines.move(to: CGPoint(x: size.width * 0.40, y: midY + 2.4))
        lines.addLine(to: CGPoint(x: size.width * 0.60, y: midY + 2.4))
        context.stroke(lines, with: .foreground, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
    }
}

