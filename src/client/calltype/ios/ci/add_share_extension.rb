require 'xcodeproj'
root = File.expand_path('..', __dir__)
project = Xcodeproj::Project.open(File.join(root, 'Runner.xcodeproj'))
runner = project.targets.find { |t| t.name == 'Runner' } or abort 'Runner target missing'
abort 'ShareExtension already exists' if project.targets.any? { |t| t.name == 'ShareExtension' }
group = project.main_group.new_group('ShareExtension', 'ShareExtension')
source = group.new_file('ShareViewController.swift')
config = group.new_file('ShareExtension.xcconfig')
group.new_file('Info.plist')
group.new_file('ShareExtension.entitlements')
extension = project.new_target(:app_extension, 'ShareExtension', :ios, '15.0')
extension.add_file_references([source])
extension.build_configurations.each do |c|
  c.base_configuration_reference = config
  c.build_settings.merge!({
    'PRODUCT_BUNDLE_IDENTIFIER' => 'cz.zcloud.jay.ShareExtension',
    'INFOPLIST_FILE' => 'ShareExtension/Info.plist',
    'CODE_SIGN_ENTITLEMENTS' => 'ShareExtension/ShareExtension.entitlements',
    'SWIFT_VERSION' => '5.0', 'APPLICATION_EXTENSION_API_ONLY' => 'YES',
    'SKIP_INSTALL' => 'YES', 'TARGETED_DEVICE_FAMILY' => '1,2',
    'GENERATE_INFOPLIST_FILE' => 'NO', 'IPHONEOS_DEPLOYMENT_TARGET' => '15.0'
  })
end
runner.add_dependency(extension)
embed = runner.new_copy_files_build_phase('Embed App Extensions')
embed.dst_subfolder_spec = '13'
embed.add_file_reference(extension.product_reference, true).settings = {'ATTRIBUTES' => ['RemoveHeadersOnCopy']}
# Flutter's Thin Binary phase must follow the embed phase to avoid a build cycle.
runner.build_phases.delete(embed)
index = runner.build_phases.index { |p| p.respond_to?(:name) && p.name == 'Thin Binary' }
runner.build_phases.insert(index || runner.build_phases.length, embed)
runner_group = project.main_group.find_subpath('Runner', false)
runner_source = runner_group.new_file('JayShareChannel.swift')
runner.add_file_references([runner_source])
project.save
# Parsing the output is a structural check, not a Swift/signing build.
checked = Xcodeproj::Project.open(File.join(root, 'Runner.xcodeproj'))
abort 'Target missing after save' unless checked.targets.any? { |t| t.name == 'ShareExtension' }
puts 'ShareExtension target and Runner channel registered'
