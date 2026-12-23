# Enforce one container registry cleanup policy on every project that has
# container images. GitLab has no instance-wide default, so this runs daily via
# gitlab-registry-cleanup-policy.timer to cover projects that start pushing.
# Projects without images are skipped: GitLab's ContainerExpirationPolicyWorker
# disables their policies daily (disable_policies_without_container_repositories).
# Deleted tags are reclaimed by the registry metadata database's online GC.
#
# Retention sizing (re-audited 2026-12-18 on 511 GB disk after hitting 100%):
# - name_regex_keep protects :latest, :main, OCI Helm charts (0.1.0-<sha>,
#   0.2.34 — ~5 MB total), and versioned release/base tags (v0.2.34, 18.3,
#   0.11.0-amd64, 2.0.3-agent-* — ~6.1 GB total) without matching commit SHAs.
# - keep_n: 10 + older_than: 14d prevents multi-GB dev/ML/sandbox repos
#   (android-emulator-kasm, augur-ml, daimyo-*) from exhausting the 511 GB disk
#   while preserving two full weeks of rollback headroom on pinned digests.
POLICY = {
  enabled: false, # Paused: the policies delete images that so/aether still pins.
  cadence: '1d',
  keep_n: 10,
  older_than: '14d',
  name_regex: '.*',
  name_regex_keep: '^(latest|main|v?[0-9]+\.[0-9]+.*)$'
}.freeze

changed = 0
failed = 0
Project.where(id: ContainerRepository.select(:project_id)).includes(:container_expiration_policy).find_each do |project|
  policy = project.container_expiration_policy || project.build_container_expiration_policy
  policy.assign_attributes(POLICY)
  next unless policy.changed?

  if policy.save
    changed += 1
  else
    failed += 1
    warn "FAIL #{project.full_path}: #{policy.errors.full_messages.join(', ')}"
  end
end

puts "registry cleanup policy: changed=#{changed} failed=#{failed}"

# Build-cache repositories (`<image>/cache`) get one tag per CI build, and
# project policies cannot expire anything younger than 7d, so they are pruned
# here to the newest CACHE_KEEP_N tags once tags are older than CACHE_OLDER_THAN.
CACHE_KEEP_N = 5
CACHE_OLDER_THAN = '1d'
CACHE_MAX_PASSES = 50 # each pass deletes at most the service's list-size limit

cache_deleted = 0
cache_failed = 0
ContainerRepository.includes(:project).where("container_repositories.name = 'cache' OR container_repositories.name LIKE '%/cache'").find_each do |repo|
  CACHE_MAX_PASSES.times do
    result = Projects::ContainerRepository::CleanupTagsService.new(
      container_repository: repo,
      current_user: nil,
      params: {
        'name_regex_delete' => '.*',
        'keep_n' => CACHE_KEEP_N,
        'older_than' => CACHE_OLDER_THAN,
        'container_expiration_policy' => true
      }
    ).execute

    if result[:status] != :success
      cache_failed += 1
      warn "FAIL #{repo.path}: #{result[:message]}"
      break
    end

    deleted = Array(result[:deleted]).size
    cache_deleted += deleted
    break if deleted.zero?
  end
end

puts "registry cache pruning: deleted_tags=#{cache_deleted} failed=#{cache_failed}"

# CI environment repositories (`<project>/ci`) accumulate hundreds of SHA and
# `in-*` input-hash tags within days. Prune them aggressively to the newest
# CI_KEEP_N tags once older than CI_OLDER_THAN while keeping :latest/:main/semver.
CI_KEEP_N = 5
CI_OLDER_THAN = '7d'
ci_deleted = 0
ci_failed = 0
ContainerRepository.includes(:project).where("container_repositories.name = 'ci' OR container_repositories.name LIKE '%/ci'").find_each do |repo|
  CACHE_MAX_PASSES.times do
    result = Projects::ContainerRepository::CleanupTagsService.new(
      container_repository: repo,
      current_user: nil,
      params: {
        'name_regex_delete' => '.*',
        'name_regex_keep' => POLICY[:name_regex_keep],
        'keep_n' => CI_KEEP_N,
        'older_than' => CI_OLDER_THAN,
        'container_expiration_policy' => true
      }
    ).execute

    if result[:status] != :success
      ci_failed += 1
      warn "FAIL #{repo.path}: #{result[:message]}"
      break
    end

    deleted = Array(result[:deleted]).size
    ci_deleted += deleted
    break if deleted.zero?
  end
end

puts "registry ci pruning: deleted_tags=#{ci_deleted} failed=#{ci_failed}"

# Intermediate `unbaked-*` build tags (e.g. deskplane android-emulator-kasm)
# are multi-GB staging artifacts and never pinned in production; prune after 1d.
unbaked_deleted = 0
unbaked_failed = 0
ContainerRepository.includes(:project).find_each do |repo|
  result = Projects::ContainerRepository::CleanupTagsService.new(
    container_repository: repo,
    current_user: nil,
    params: {
      'name_regex_delete' => '^unbaked-.*$',
      'keep_n' => 0,
      'older_than' => '1d',
      'container_expiration_policy' => true
    }
  ).execute

  if result[:status] != :success
    unbaked_failed += 1
    warn "FAIL unbaked #{repo.path}: #{result[:message]}"
  else
    unbaked_deleted += Array(result[:deleted]).size
  end
end

puts "registry unbaked pruning: deleted_tags=#{unbaked_deleted} failed=#{unbaked_failed}"
exit(failed.zero? && cache_failed.zero? && ci_failed.zero? && unbaked_failed.zero? ? 0 : 1)
