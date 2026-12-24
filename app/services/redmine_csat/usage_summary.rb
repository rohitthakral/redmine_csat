# frozen_string_literal: true

module RedmineCsat
  # Figures for a set of delivered surveys and finished issues (all projects,
  # one project or one month), and the resulting usage status.
  class UsageSummary
    # One delivered survey. `rating` is nil until the customer answers.
    Survey = Struct.new(:project_id, :sent_at, :rating, :commented, keyword_init: true)

    COVERAGE_TARGET = 80
    RESPONSE_TARGET = 20
    # The response rate is not judged on fewer surveys than this, and surveys
    # newer than the grace period only count once they are answered.
    MINIMUM_SURVEYS = 5
    RESPONSE_GRACE = 3.days

    # Most serious first.
    STATUSES = %i[not_sending missing_surveys low_response working nothing_due].freeze

    attr_reader :surveys, :surveyed, :skipped

    # surveyed: number of finished issues that have a delivered survey
    # skipped: { reason => count } for finished issues without one
    def initialize(surveys, surveyed: 0, skipped: {})
      @surveys = surveys
      @surveyed = surveyed
      @skipped = skipped
    end

    # One summary for several, for example a total row.
    def self.combine(summaries)
      new(summaries.flat_map(&:surveys),
          surveyed: summaries.sum(&:surveyed),
          skipped: summaries.map(&:skipped).reduce({}) { |all, skipped| all.merge(skipped) { |_, a, b| a + b } })
    end

    def sent = surveys.size
    def submitted = answered.size
    def comments = surveys.count(&:commented)
    def rating_count(rating) = answered.count { |survey| survey.rating == rating }
    def response_rate = percentage(submitted, sent)
    def csat = percentage(rating_count(RedmineCsatResponse::GREAT), submitted)
    def expired = surveys.count { |survey| survey.rating.nil? && expired?(survey) }
    def awaiting = sent - submitted - expired

    # Surveys matching one of UsageReport::FILTERS.
    def count_for(filter)
      case filter
      when 'awaiting' then awaiting
      when 'expired' then expired
      else rating_count(RedmineCsatResponse::RATINGS.fetch(filter))
      end
    end

    # From 1 (Poor) to 3 (Great).
    def average_rating
      (answered.sum(&:rating).to_f / submitted).round(2) if submitted.positive?
    end

    def finished = surveyed + skipped.values.sum
    def missed = skipped.sum { |reason, count| SkipDiagnosis.problem?(reason) ? count : 0 }
    def due = surveyed + missed
    # Share of the issues that should have had a survey and did.
    def coverage = percentage(surveyed, due)

    def status
      return :not_sending if surveyed.zero? && sent.zero? && missed.positive?
      return :nothing_due if sent.zero? && due.zero?
      return :missing_surveys if due.positive? && coverage < COVERAGE_TARGET
      return :low_response if low_response?

      :working
    end

    def low_response?
      settled = surveys.select { |survey| survey.rating || survey.sent_at < RESPONSE_GRACE.ago }
      settled.size >= MINIMUM_SURVEYS && percentage(submitted, settled.size) < RESPONSE_TARGET
    end

    private

    def answered
      @answered ||= surveys.select(&:rating)
    end

    def expired?(survey)
      days = Settings.link_validity_days
      days.positive? && survey.sent_at < days.days.ago
    end

    # nil when there is nothing to measure, so that "no data" is not shown as 0%.
    def percentage(part, total)
      (100.0 * part / total).round(1) if total.positive?
    end
  end
end
