#!/usr/bin/env ruby
# Wire the native engine into Nyora.xcodeproj:
#   1. add NyoraLocalEngine.swift to the iOS app target's sources
#   2. link + embed NyoraEngine.xcframework
#   3. add the framework search path
require 'xcodeproj'

proj_path = File.expand_path(File.join(__dir__, '..', '..', 'Nyora.xcodeproj'))
proj = Xcodeproj::Project.open(proj_path)
target = proj.targets.find { |t| t.name == 'Nyora (iOS)' } or abort('no iOS target')

# --- 1. NyoraLocalEngine.swift into sources ---
unless proj.files.any? { |f| f.path&.end_with?('NyoraLocalEngine.swift') }
  ref = proj.files.find { |f| f.path&.end_with?('NyoraSource.swift') }
  group = ref.parent
  swift = group.new_file('NyoraLocalEngine.swift')
  target.add_file_references([swift])
  puts "added NyoraLocalEngine.swift to sources (group #{group.display_name})"
else
  puts 'NyoraLocalEngine.swift already referenced'
end

# --- 2. NyoraEngine.xcframework: link + embed ---
xcf_rel = 'vendor/nyora-engine/NyoraEngine.xcframework'
frameworks_group = proj.main_group.find_subpath('Frameworks', true)
frameworks_group.set_source_tree('SOURCE_ROOT') rescue nil
xcf = proj.files.find { |f| f.path == xcf_rel } || frameworks_group.new_file(xcf_rel)

# link
unless target.frameworks_build_phase.files_references.include?(xcf)
  target.frameworks_build_phase.add_file_reference(xcf)
end
# embed (Copy Files -> Frameworks, code-sign on copy)
embed = target.copy_files_build_phases.find { |p| p.symbol_dst_subfolder_spec == :frameworks && p.name == 'Embed Frameworks' }
embed ||= target.new_copy_files_build_phase('Embed Frameworks')
embed.symbol_dst_subfolder_spec = :frameworks
unless embed.files_references.include?(xcf)
  bf = embed.add_file_reference(xcf)
  bf.settings = { 'ATTRIBUTES' => ['CodeSignOnCopy', 'RemoveHeadersOnCopy'] }
end
puts 'linked + embedded NyoraEngine.xcframework'

# --- 3. build settings ---
target.build_configurations.each do |c|
  fsp = c.build_settings['FRAMEWORK_SEARCH_PATHS'] || ['$(inherited)']
  fsp = [fsp] unless fsp.is_a?(Array)
  fsp << '$(PROJECT_DIR)/vendor/nyora-engine' unless fsp.include?('$(PROJECT_DIR)/vendor/nyora-engine')
  c.build_settings['FRAMEWORK_SEARCH_PATHS'] = fsp
end

proj.save
puts 'saved project'
