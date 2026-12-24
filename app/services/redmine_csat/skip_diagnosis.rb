# frozen_string_literal: true

module RedmineCsat
  # Explains, after the fact, why finished issues have no delivered survey.
  #
  # Reasons are not stored when a survey is skipped, so they are worked out by
  # applying today's settings to the moment each issue reached a trigger
  # status. The order of the checks matches Eligibility.
  class SkipDiagnosis
    # The survey was held back by a rule that an administrator chose.
    EXPECTED = %w[csat_follow_up_issue sending tracker_not_configured issue_too_young
                  insufficient_time_logged cooldown_active].freeze
    # A survey was due, but the customer did not get one.
    PROBLEMS = %w[customer_not_found delivery_unconfirmed not_sent].freeze

    def self.problem?(reason) = PROBLEMS.include?(reason)

    # finished: { issue_id => time the issue reached a trigger status }
    def initialize(finished)
      @finished = finished
    end

    # Returns { issue => reason }.
    def call
      issues = Issue.where(id: @finished.keys)
                    .preload(:project, :author, :assigned_to, :watcher_users, :custom_values).to_a
      issues.index_with { |issue| reason_for(issue, @finished[issue.id]) }
    end

    private

    def reason_for(issue, finished_at)
      return 'csat_follow_up_issue' if follow_up_ids.include?(issue.id)
      return (requests[issue.id].stale_pending? ? 'delivery_unconfirmed' : 'sending') if requests.key?(issue.id)
      return 'tracker_not_configured' unless Settings.tracker_surveyed?(issue.tracker_id)
      return 'issue_too_young' if issue.created_on > finished_at - Settings.minimum_issue_age_hours.hours
      return 'insufficient_time_logged' if insufficient_time_logged?(issue, finished_at)

      email = EmailNormalizer.call(CustomerResolver.new(issue).call&.email)
      return 'customer_not_found' unless email
      return 'cooldown_active' if cooldown_active?(issue, email, finished_at)

      'not_sent'
    end

    def follow_up_ids
      @follow_up_ids ||= RedmineCsatResponse.where(follow_up_issue_id: @finished.keys).pluck(:follow_up_issue_id).to_set
    end

    def requests
      @requests ||= RedmineCsatRequest.where(issue_id: @finished.keys).index_by(&:issue_id)
    end

    # Time added after the issue was finished could not have counted.
    def insufficient_time_logged?(issue, finished_at)
      required = Settings.minimum_time_logged_hours
      return false unless required.positive?

      logged = time_entries.fetch(issue.id, []).sum { |_, hours, created_on| created_on <= finished_at ? hours : 0 }
      logged + 0.0001 < required
    end

    def time_entries
      @time_entries ||= TimeEntry.where(issue_id: @finished.keys).pluck(:issue_id, :hours, :created_on).group_by(&:first)
    end

    def cooldown_active?(issue, email, finished_at)
      days = Settings.cooldown_days
      return false unless days.positive?

      RedmineCsatRequest.suppressing
                        .where(recipient_email_normalized: email, sent_at: (finished_at - days.days)..finished_at)
                        .where.not(issue_id: issue.id)
                        .exists?
    end
  end
end
