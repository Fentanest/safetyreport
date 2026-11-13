# Standalone simulator UI-test controller; never edits Runner project settings.
require 'xcodeproj'
require 'fileutils'
root = ARGV.fetch(0)
FileUtils.mkdir_p(root)
source = File.join(root, 'Rotation.swift')
File.write(source, <<~SWIFT)
  import XCTest
  final class Rotation: XCTestCase {
    func testLandscape() {
      let app = XCUIApplication(bundleIdentifier: "com.fentanest.mysafetyreport")
      app.activate()
      XCUIDevice.shared.orientation = .landscapeLeft
      XCTAssertEqual(XCUIDevice.shared.orientation, .landscapeLeft)
    }
    func testPortrait() {
      let app = XCUIApplication(bundleIdentifier: "com.fentanest.mysafetyreport")
      app.activate()
      XCUIDevice.shared.orientation = .portrait
      XCTAssertEqual(XCUIDevice.shared.orientation, .portrait)
    }
  }
SWIFT
project = Xcodeproj::Project.new(File.join(root, 'Rotation.xcodeproj'))
target = project.new_target(:ui_test_bundle, 'Rotation', :ios, '15.0')
target.add_file_references([project.main_group.new_file(source)])
target.build_configurations.each do |config|
  config.build_settings.merge!({
    'SWIFT_VERSION' => '5.0', 'GENERATE_INFOPLIST_FILE' => 'YES',
    'PRODUCT_BUNDLE_IDENTIFIER' => 'com.fentanest.s6rotation',
    'CODE_SIGNING_ALLOWED' => 'NO',
    'FRAMEWORK_SEARCH_PATHS' => ['$(inherited)', '$(PLATFORM_DIR)/Developer/Library/Frameworks'],
    'SUPPORTED_PLATFORMS' => 'iphonesimulator',
  })
end
project.save
scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(target)
scheme.add_test_target(target)
scheme.save_as(root + '/Rotation.xcodeproj', 'Rotation', true)
