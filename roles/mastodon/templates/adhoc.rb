# Custom Prometheus metrics for Mastodon (users, statuses, media, moderation,
# federation), served by the Mastodon Prometheus exporter next to the web and
# Sidekiq metrics. All the metric names start with `mastodon_`.
#
# As per https://github.com/discourse/prometheus_exporter?tab=readme-ov-file#global-metrics-in-a-custom-type-collector
#
# How it works:
#   - A background thread computes the metrics every REFRESH_INTERVAL seconds;
#     /metrics serves the last values. The values can thus be up to 5 minutes
#     old, and after a restart there are no ad hoc metrics until the first
#     computation ends.
#   - `mastodon_adhoc_last_refresh` gives the time of the last computation.
#     Alert on `time() - mastodon_adhoc_last_refresh > 900`: if the computation
#     fails, the old values are served and the error only goes to the logs
#     ("[adhoc] ...").
#   - `mastodon_users` counts each user once, with the labels `confirmed`,
#     `approved` and `disabled` ("true" or "false"). Use
#     `sum(mastodon_users)` for the total and `sum by (label)` for a state.
#   - `mastodon_sign_in_count` is a gauge of the sum of all sign-ins: use
#     `rate()` on it.

unless defined? Rails
  require File.expand_path("../../config/environment", __FILE__)
end

class MastodonAdHocCollector < PrometheusExporter::Server::TypeCollector
  # The metrics are computed in a background thread every REFRESH_INTERVAL
  # seconds, and /metrics serves the last values. A slow query therefore cannot
  # make /metrics time out (which also drops the web and Sidekiq metrics).
  REFRESH_INTERVAL = 300 # seconds

  def initialize
    super
    @metrics = []
    Thread.new do
      loop do
        begin
          ActiveRecord::Base.connection_pool.with_connection { @metrics = collect_metrics }
        rescue StandardError => e
          warn "[adhoc] #{e.class}: #{e.message}"
        end
        sleep REFRESH_INTERVAL
      end
    end
  end

  def type
    "unused, yet required by the superclass for some reason?"
  end

  def metrics
    @metrics
  end

  def collect_metrics
    local_accounts = Account.where(domain: nil).select(:id)

    # Count users
    user_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_user_count', 'Number of Mastodon users')
    user_count_gauge.observe User.count

    # Count users by state. Each user is in exactly one series, so
    # sum(mastodon_users) is the total and sum by (label) gives each state.
    users_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_users', 'Number of Mastodon users by state')
    to_bool = ActiveModel::Type::Boolean.new
    User.group(Arel.sql('confirmed_at IS NOT NULL'), :approved, :disabled).count.each do |(confirmed, approved, disabled), count|
      users_gauge.observe count,
                          confirmed: to_bool.cast(confirmed).to_s,
                          approved: to_bool.cast(approved).to_s,
                          disabled: to_bool.cast(disabled).to_s
    end

    # Count users who signed in, and users created, during the period
    signed_in_users_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_signed_in_users', 'Number of Mastodon users who signed in during the period')
    new_users_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_new_users', 'Number of Mastodon users created during the period')
    { '1d' => 1.day, '7d' => 7.days, '30d' => 30.days }.each do |period, duration|
      signed_in_users_gauge.observe User.where('current_sign_in_at > ?', duration.ago).count, period: period
      new_users_gauge.observe User.where('created_at > ?', duration.ago).count, period: period
    end

    # Count all sign-ins (use rate() in Prometheus)
    sign_in_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_sign_in_count', 'Number of Mastodon sign-ins')
    sign_in_count_gauge.observe User.sum(:sign_in_count)

    # Numbers shown on the public pages (about, nodeinfo), cached by Mastodon
    instance = InstancePresenter.new

    public_user_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_public_user_count', 'Number of Mastodon users as shown on the public pages')
    public_user_count_gauge.observe instance.user_count

    active_users_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_active_users', 'Number of Mastodon active users')
    active_users_gauge.observe instance.active_user_count(4), period: '4w'

    known_instances_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_known_instances', 'Number of known instances')
    known_instances_gauge.observe instance.domain_count

    # Count all statuses
    status_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_status_count', 'Number of Mastodon statuses')
    status_count_gauge.observe Status.count

    # Count local statuses
    local_status_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_status_count', 'Number of Mastodon local statuses')
    local_status_count_gauge.observe Status.where(local: true).count

    # Count local statuses by visibility
    local_statuses_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_statuses', 'Number of Mastodon local statuses by visibility')
    Status.where(local: true).reorder(nil).group(:visibility).count.each do |visibility, count|
      local_statuses_gauge.observe count, visibility: visibility.to_s
    end

    # Counting boosts (repost)
    boost_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_boost_count', 'Number of Mastodon boosts')
    boost_count_gauge.observe Status.where.not(reblog_of_id: nil).count

    # Counting boosts of local statuses
    local_boost_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_boost_count', 'Number of Mastodon local boosts')
    local_boost_count_gauge.observe Status.joins('JOIN statuses as original_statuses ON statuses.reblog_of_id = original_statuses.id')
                                          .where('original_statuses.local': true)
                                          .count

    # Counting favourites (likes)
    favourite_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_favourite_count', 'Number of Mastodon favourites')
    favourite_count_gauge.observe Favourite.count

    # Count local favourites
    local_favourite_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_favourite_count', 'Number of Mastodon local favourites')
    local_favourite_count_gauge.observe Favourite.joins(:status)
                                                 .where(statuses: { local: true })
                                                 .count

    # Count polls of local accounts
    local_poll_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_poll_count', 'Number of Mastodon local polls')
    local_poll_count_gauge.observe Poll.where(account_id: local_accounts).count

    # Count hashtags used in local statuses
    local_hashtag_count_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_hashtag_count', 'Number of hashtags used in Mastodon local statuses')
    local_hashtag_count_gauge.observe Tag.joins(:statuses)
                                         .where(statuses: { local: true })
                                         .distinct
                                         .count

    # Size of the media of local accounts
    local_media_bytes_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_local_media_bytes', 'Size of the Mastodon local media, in bytes')
    local_media_bytes_gauge.observe MediaAttachment.where(account_id: local_accounts).sum(:file_file_size)

    # Count unresolved reports
    open_reports_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_open_reports', 'Number of Mastodon unresolved reports')
    open_reports_gauge.observe Report.where(action_taken_at: nil).count

    # Count instances that Mastodon stopped delivering to
    unavailable_domains_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_unavailable_domains', 'Number of unavailable instances')
    unavailable_domains_gauge.observe UnavailableDomain.count

    # Count blocked domains
    domain_blocks_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_domain_blocks', 'Number of blocked domains')
    domain_blocks_gauge.observe DomainBlock.count

    # Count follows between local and remote accounts
    remote_follows_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_remote_follows', 'Number of follows between local and remote accounts')
    remote_follows_gauge.observe Follow.joins(:account)
                                       .where(target_account_id: local_accounts)
                                       .where.not(accounts: { domain: nil })
                                       .count, direction: 'in'
    remote_follows_gauge.observe Follow.joins(:target_account)
                                       .where(account_id: local_accounts)
                                       .where.not(accounts: { domain: nil })
                                       .count, direction: 'out'

    # Last time the metrics were computed
    last_refresh_gauge = PrometheusExporter::Metric::Gauge.new('mastodon_adhoc_last_refresh', 'Last time the Mastodon ad hoc metrics were computed (Unix time)')
    last_refresh_gauge.observe Time.now.to_i

    [
      user_count_gauge,
      users_gauge,
      signed_in_users_gauge,
      new_users_gauge,
      sign_in_count_gauge,
      public_user_count_gauge,
      active_users_gauge,
      known_instances_gauge,
      status_count_gauge,
      local_status_count_gauge,
      local_statuses_gauge,
      boost_count_gauge,
      local_boost_count_gauge,
      favourite_count_gauge,
      local_favourite_count_gauge,
      local_poll_count_gauge,
      local_hashtag_count_gauge,
      local_media_bytes_gauge,
      open_reports_gauge,
      unavailable_domains_gauge,
      domain_blocks_gauge,
      remote_follows_gauge,
      last_refresh_gauge
    ]
  end
end
