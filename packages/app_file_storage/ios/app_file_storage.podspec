Pod::Spec.new do |s|
  s.name = 'app_file_storage'
  s.version = '0.1.0'
  s.summary = 'Checked Darwin file core and storage lifecycle glue.'
  s.description = s.summary
  s.homepage = 'https://github.com/Fentanest/safetyreport-mobile'
  s.license = { :type => 'Proprietary' }
  s.author = { 'Fentanest' => 'Fentanest' }
  s.source = { :path => '.' }
  s.source_files = 'Classes/**/*.{h,m,c}'
  s.public_header_files = 'Classes/AppFileStoragePlugin.h'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'
  # Sole link owner. No native asset or engine-local dynamic-library copy.
  s.static_framework = true
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  # Dart process lookups must survive the final app's dead stripping too.
  s.user_target_xcconfig = { 'OTHER_LDFLAGS' => '$(inherited) -Wl,-u,_sr_storage_abi_version -Wl,-u,_sr_storage_health -Wl,-u,_sr_storage_uncertain -Wl,-u,_sr_sqlite_child_acquire -Wl,-u,_sr_error_kind -Wl,-u,_sr_root_open -Wl,-u,_sr_open -Wl,-u,_sr_close -Wl,-u,_sr_protection_class -Wl,-u,_sr_stat -Wl,-u,_sr_matches -Wl,-u,_sr_read -Wl,-u,_sr_write -Wl,-u,_sr_sync -Wl,-u,_sr_range -Wl,-u,_sr_mkdir -Wl,-u,_sr_rename -Wl,-u,_sr_unlink -Wl,-u,_sr_owner_register -Wl,-u,_sr_owner_enter -Wl,-u,_sr_owner_detach -Wl,-u,_sr_owner_state -Wl,-u,_sr_lease_acquire -Wl,-u,_sr_lease_check -Wl,-u,_sr_lease_release -Wl,-u,_sr_lease_acquire_tagged -Wl,-u,_sr_lease_tag -Wl,-u,_sr_claim_begin -Wl,-u,_sr_claim_result -Wl,-u,_sr_claim_done -Wl,-u,_sr_reclaim_finish -Wl,-u,_sr_exchange_adopt -Wl,-u,_sr_registry_list -Wl,-u,_sr_registry_counts -Wl,-u,_sr_registry_snapshot -Wl,-u,_sr_io_worker_register -Wl,-u,_sr_io_worker_root -Wl,-u,_sr_io_worker_open -Wl,-u,_sr_io_worker_close -Wl,-u,_sr_io_worker_reap -Wl,-u,_sr_owner_creator_exit -Wl,-u,_sr_tree_create -Wl,-u,_sr_tree_begin -Wl,-u,_sr_tree_end -Wl,-u,_sr_tree_check -Wl,-u,_sr_tree_remove -Wl,-u,_sr_tree_remove_empty -Wl,-u,_sr_private_activity_begin -Wl,-u,_sr_private_activity_end -Wl,-u,_sr_io_worker_open_permitted -Wl,-u,_sr_io_worker_path' }
end
