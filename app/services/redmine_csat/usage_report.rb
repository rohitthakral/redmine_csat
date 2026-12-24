# frozen_string_literal: true

module RedmineCsat
  # Shows whether CSAT is being used properly across a set of projects: what
  # was sent, what came back, and which finished issues got no survey.
  #
  # Survey figures cover surveys sent in the period. Coverage covers issues
  # that reached a trigger status in the period. Only issues visible to the
  # user are included.
  class UsageReport
    # Working out why an issue has no survey takes several queries, so only
    # the most recent ones are examined.
    DIAGNOSIS_LIMIT = 500

    FILTERS = %w[great okay poor awaiting submitted commented expired unconfirmed].freeze

    attr_reader :projects

    # issue_status: 'open', 'closed' or a status id; the current status counts.
    def initialize(projects, from: nil, to: nil, issue_status: nil, user: User.current)
      @projects = projects.to_a
      @user = user
      @issue_status = issue_status
      @from = day_start(from) if from
      @to = day_start(to + 1) if to
    end

    def overall
      @overall ||= UsageSummary.new(surveys, surveyed: surveyed_ids.size, skipped: skipped.values.tally)
    end

    # { project => summary }, the projects that need attention first.
    def by_project
      @by_project ||= begin
        surveys_by_project = surveys.group_by(&:project_id)
        surveyed_by_project = Issue.where(id: surveyed_ids).group(:project_id).count
        skipped_by_project = skipped.group_by { |issue, _| issue.project_id }
        summaries = projects.index_with do |project|
          UsageSummary.new(surveys_by_project.fetch(project.id, []),
                           surveyed: surveyed_by_project.fetch(project.id, 0),
                           skipped: skipped_by_project.fetch(project.id, []).map(&:last).tally)
        end
        summaries.sort_by { |project, summary| [UsageSummary::STATUSES.index(summary.status), project.name.downcase] }
                 .to_h
      end
    end

    # The projects that have a survey matching the filter.
    def projects_matching(filter)
      return by_project unless filter

      ids = Issue.where(id: survey_requests(filter).reorder(nil).select(:issue_id)).distinct.pluck(:project_id)
      by_project.select { |project, _| ids.include?(project.id) }
    end

    # { first day of month => summary }, newest first.
    def by_month
      surveys.group_by { |survey| @user.time_to_date(survey.sent_at).beginning_of_month }
             .sort.reverse.to_h.transform_values { |group| UsageSummary.new(group) }
    end

    # { reason => issues }, the most frequent first.
    def skipped_by_reason
      skipped.group_by(&:last).transform_values { |pairs| pairs.map(&:first) }
             .sort_by { |reason, issues| [SkipDiagnosis.problem?(reason) ? 0 : 1, -issues.size] }.to_h
    end

    # Finished issues without a survey that were not examined.
    def undiagnosed_count
      [unsurveyed.size - DIAGNOSIS_LIMIT, 0].max
    end

    def unconfirmed_count
      @unconfirmed_count ||= requests.stale_pending.count
    end

    def poor_without_follow_up
      RedmineCsatResponse.where(request_id: requests.delivered.select(:id), rating: RedmineCsatResponse::POOR,
                                follow_up_issue_id: nil).count
    end

    # The survey emails themselves, newest first.
    def survey_requests(filter = nil)
      scope = requests.left_joins(:csat_response)
      scope =
        case filter
        when 'submitted' then scope.where.not(redmine_csat_responses: { id: nil })
        when *RedmineCsatResponse::RATINGS.keys
          scope.where(redmine_csat_responses: { rating: RedmineCsatResponse::RATINGS[filter] })
        when 'commented' then scope.where.not(redmine_csat_responses: { comment: nil })
        when 'awaiting' then unanswered(scope).where('redmine_csat_requests.sent_at >= ?', expiry_cutoff)
        when 'expired' then unanswered(scope).where('redmine_csat_requests.sent_at < ?', expiry_cutoff)
        when 'unconfirmed' then scope.stale_pending
        else scope
        end
      scope.order(sent_at: :desc, id: :desc)
    end

    # Plugin settings that stop surveys, or make the ratings unreliable.
    def setup_problems
      problems = []
      problems << :disabled unless Settings.enabled?
      problems << :no_trigger_status if Settings.trigger_status_ids.empty?
      problems << :no_recipient if Settings.role_id.nil? && Settings.owner_email_custom_field_ids.empty?
      problems << :mail_off unless RedmineCsatMailer.perform_deliveries
      problems << :auto_submit if Settings.auto_submit_vote?
      problems
    end

    # Usage status of all projects together. Nothing can be sent while the
    # setup is incomplete, whatever happened earlier in the period.
    def status
      (setup_problems - [:auto_submit]).any? ? :not_sending : overall.status
    end

    private

    def visible_issue_ids
      scope = Issue.visible(@user).where(project_id: projects.map(&:id))
      scope =
        case @issue_status
        when nil then scope
        when 'open', 'closed' then scope.where(status_id: IssueStatus.where(is_closed: @issue_status == 'closed').select(:id))
        else scope.where(status_id: @issue_status)
        end
      scope.select(:id)
    end

    def requests
      in_period(RedmineCsatRequest.where(issue_id: visible_issue_ids), 'redmine_csat_requests.sent_at')
    end

    def unanswered(scope)
      scope.delivered.where(redmine_csat_responses: { id: nil })
    end

    def expiry_cutoff
      days = Settings.link_validity_days
      days.positive? ? days.days.ago : Time.utc(1970)
    end

    def surveys
      @surveys ||=
        requests.delivered.joins(:issue).left_joins(:csat_response)
                .pluck('issues.project_id', 'redmine_csat_requests.sent_at', 'redmine_csat_responses.rating',
                       Arel.sql('CASE WHEN redmine_csat_responses.comment IS NULL THEN 0 ELSE 1 END'))
                .map do |project_id, sent_at, rating, commented|
          UsageSummary::Survey.new(project_id: project_id, sent_at: sent_at, rating: rating, commented: commented == 1)
        end
    end

    # { issue_id => last time it reached a trigger status in the period }.
    # Issues finished before the first survey on this Redmine are left out:
    # CSAT was not in use yet.
    def finished
      @finished ||= begin
        scope = JournalDetail.joins(:journal)
                             .where(property: 'attr', prop_key: 'status_id',
                                    value: Settings.trigger_status_ids.map(&:to_s))
                             .where(journals: { journalized_type: 'Issue', journalized_id: visible_issue_ids })
        scope = in_period(scope, 'journals.created_on')
        first_survey = RedmineCsatRequest.minimum(:sent_at)
        scope = scope.where('journals.created_on >= ?', first_survey.beginning_of_day) if first_survey
        scope.group('journals.journalized_id').maximum('journals.created_on')
      end
    end

    def surveyed_ids
      @surveyed_ids ||= RedmineCsatRequest.delivered.where(issue_id: finished.keys).pluck(:issue_id)
    end

    def unsurveyed
      @unsurveyed ||= finished.except(*surveyed_ids)
    end

    def skipped
      @skipped ||= SkipDiagnosis.new(unsurveyed.max_by(DIAGNOSIS_LIMIT, &:last).to_h).call
    end

    def in_period(scope, column)
      scope = scope.where("#{column} >= ?", @from) if @from
      scope = scope.where("#{column} < ?", @to) if @to
      scope
    end

    # Midnight in the user's time zone, matching how Redmine shows times.
    def day_start(date)
      @user.time_zone ? date.in_time_zone(@user.time_zone) : date.to_time
    end
  end
end
