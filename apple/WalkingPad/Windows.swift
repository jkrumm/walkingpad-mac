import BasaltApp
import SwiftUI

extension EnvironmentValues {
  /// Opens the app's windows and keeps its Dock icon; nil where a view is drawn without an app.
  @Entry var windows: WindowCoordinator?
}
