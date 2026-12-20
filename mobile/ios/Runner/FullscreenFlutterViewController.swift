import Flutter
import UIKit

final class FullscreenFlutterViewController: FlutterViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    edgesForExtendedLayout = .all
    view.insetsLayoutMarginsFromSafeArea = false
    additionalSafeAreaInsets = .zero
  }

  var immersiveSession = false {
    didSet {
      setNeedsStatusBarAppearanceUpdate()
      setNeedsUpdateOfHomeIndicatorAutoHidden()
      setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }
  }

  override var prefersStatusBarHidden: Bool { immersiveSession }
  override var prefersHomeIndicatorAutoHidden: Bool { immersiveSession }
  override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
    immersiveSession ? .all : []
  }
}
