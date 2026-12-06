import SwiftUI
import UIKit
#if ADS
import GoogleMobileAds
import UserMessagingPlatform
#endif

/// AdMob IDs. Release builds use the production units; Debug builds use Google's public test units,
/// because tapping or loading production ads while developing counts as invalid traffic.
enum AdUnits {
    #if DEBUG
    static let banner = "ca-app-pub-3940256099942544/2435281174"
    static let interstitial = "ca-app-pub-3940256099942544/4411468910"
    static let rewardedInterstitial = "ca-app-pub-3940256099942544/6978759866"
    #else
    static let banner = "ca-app-pub-2764496701411097/8751469317"
    static let interstitial = "ca-app-pub-2764496701411097/2091012996"
    static let rewardedInterstitial = "ca-app-pub-2764496701411097/7438387643"
    #endif
}

/// Ads in the free build:
/// - an adaptive banner under the downloads list;
/// - an interstitial before each download starts (one per batch, e.g. "Download all");
/// - an opt-in rewarded interstitial in Settings that removes ads for 2 hours.
/// Nothing loads until the UMP consent flow allows it. In ReyDL Pro every call is a no-op.
@MainActor
final class AdsManager: ObservableObject {
    static let shared = AdsManager()

    static var isEnabledInBuild: Bool {
        #if ADS
        true
        #else
        false
        #endif
    }

    @Published private(set) var started = false
    @Published private(set) var rewardedReady = false
    @Published private(set) var privacyOptionsRequired = false
    @Published private(set) var adFreeUntil: Date = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "adFreeUntil"))

    static let rewardDuration: TimeInterval = 2 * 3600

    private var lastInterstitial = Date.distantPast

    var showsAds: Bool { Self.isEnabledInBuild && started && Date() >= adFreeUntil }

    #if ADS
    private var interstitial: InterstitialAd?
    private var rewarded: RewardedInterstitialAd?
    #endif

    func start() async {
        #if ADS
        guard !started else { return }
        let consent = ConsentInformation.shared
        do {
            try await consent.requestConsentInfoUpdate(with: RequestParameters())
            try await ConsentForm.loadAndPresentIfRequired(from: nil)
        } catch {
            // Consent info unavailable: fall through and respect whatever was stored before.
        }
        privacyOptionsRequired = consent.privacyOptionsRequirementStatus == .required
        guard consent.canRequestAds else { return }
        await MobileAds.shared.start()
        started = true
        await loadInterstitial()
        await loadRewarded()
        #endif
    }

    /// Lets users change their consent choice later (required by GDPR when the form applies).
    func presentPrivacyOptions() async {
        #if ADS
        try? await ConsentForm.presentPrivacyOptionsForm(from: nil)
        #endif
    }

    func downloadCompleted() {}

    private var pendingAd: Task<Void, Never>?

    /// Plays an interstitial and returns once it is dismissed, so the download starts after the ad.
    /// Downloads added while an ad is up share it. Never blocks a download for long: if no ad can be
    /// loaded within a few seconds (no fill, offline), the download starts without one.
    func beforeDownload() async {
        #if ADS
        if let pendingAd { return await pendingAd.value }
        guard showsAds, UIApplication.shared.applicationState == .active,
              Date().timeIntervalSince(lastInterstitial) >= Self.batchWindow else { return }
        let t = Task { @MainActor in
            if interstitial == nil {
                await withTaskGroup(of: Void.self) { g in
                    g.addTask { @MainActor in await self.loadInterstitial() }
                    g.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                    await g.next()
                    g.cancelAll()
                }
            }
            guard let ad = interstitial, let root = Self.topViewController() else { return }
            interstitial = nil
            lastInterstitial = Date()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let d = DismissWaiter { c.resume() }
                ad.fullScreenContentDelegate = d
                objc_setAssociatedObject(ad, &DismissWaiter.key, d, .OBJC_ASSOCIATION_RETAIN)
                ad.present(from: root)
            }
            Task { await self.loadInterstitial() }
        }
        pendingAd = t
        await t.value
        pendingAd = nil
        #endif
    }

    /// Several downloads started together (one tap) see one ad, not one each.
    static let batchWindow: TimeInterval = 3

    /// Shows the rewarded interstitial; on reward, ads are hidden for [rewardDuration].
    func showRewarded() {
        #if ADS
        guard let ad = rewarded, let root = Self.topViewController() else { return }
        rewarded = nil
        rewardedReady = false
        ad.present(from: root) { [weak self] in
            Task { @MainActor in self?.grantAdFree() }
        }
        Task { await loadRewarded() }
        #endif
    }

    private func grantAdFree() {
        adFreeUntil = Date().addingTimeInterval(Self.rewardDuration)
        UserDefaults.standard.set(adFreeUntil.timeIntervalSince1970, forKey: "adFreeUntil")
    }

    #if ADS
    private func loadInterstitial() async {
        interstitial = try? await InterstitialAd.load(with: AdUnits.interstitial, request: Request())
    }

    private func loadRewarded() async {
        rewarded = try? await RewardedInterstitialAd.load(with: AdUnits.rewardedInterstitial, request: Request())
        rewardedReady = rewarded != nil
    }
    #endif

    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// Anchored adaptive banner. Renders nothing in ReyDL Pro, before consent, or during an ad-free reward.
struct AdBanner: View {
    @ObservedObject private var ads = AdsManager.shared

    var body: some View {
        #if ADS
        if ads.showsAds {
            GeometryReader { geo in
                BannerRepresentable(width: geo.size.width)
            }
            .frame(height: currentOrientationAnchoredAdaptiveBanner(width: UIScreen.main.bounds.width).size.height)
        }
        #else
        EmptyView()
        #endif
    }
}

#if ADS
/// Resumes once the full-screen ad is gone (dismissed or failed to show).
private final class DismissWaiter: NSObject, FullScreenContentDelegate {
    nonisolated(unsafe) static var key = 0
    private var done: (() -> Void)?
    init(_ done: @escaping () -> Void) { self.done = done }
    private func finish() { done?(); done = nil }
    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) { finish() }
    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) { finish() }
}

private struct BannerRepresentable: UIViewRepresentable {
    let width: CGFloat

    func makeUIView(context: Context) -> BannerView {
        let banner = BannerView(adSize: currentOrientationAnchoredAdaptiveBanner(width: max(width, 320)))
        banner.adUnitID = AdUnits.banner
        banner.rootViewController = AdsManager.topViewController()
        banner.load(Request())
        return banner
    }

    func updateUIView(_ banner: BannerView, context: Context) {
        let size = currentOrientationAnchoredAdaptiveBanner(width: max(width, 320))
        if !isAdSizeEqualToSize(size1: banner.adSize, size2: size) {
            banner.adSize = size
            banner.load(Request())
        }
    }
}
#endif
