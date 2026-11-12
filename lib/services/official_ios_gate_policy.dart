/// Both build permission and preparation are required. Product builds always deny.
/// Kept free of Flutter dependencies so the product-mode branch is AOT tested.
bool officialIosFixtureAvailable({
  bool release = const bool.fromEnvironment('dart.vm.product'),
  bool fixtureBuild = const bool.fromEnvironment('SR_OFFICIAL_IOS_TEST'),
  required bool prepared,
}) => !release && fixtureBuild && prepared;
