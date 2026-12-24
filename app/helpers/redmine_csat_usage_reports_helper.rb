# frozen_string_literal: true

module RedmineCsatUsageReportsHelper
  def csat_percent(value)
    value ? "#{value}%" : '-'
  end

  def csat_rating_label(rating_name)
    RedmineCsat::Settings.labels[rating_name.to_sym]
  end

  def csat_survey_state_label(survey)
    state = if survey.csat_response then :submitted
            elsif survey.stale_pending? then :unconfirmed
            elsif !survey.delivered? then :sending
            elsif survey.expired? then :expired
            else :awaiting
            end
    l("label_csat_state_#{state}")
  end

  def csat_usage_status_tag(status)
    content_tag(:span, l("label_csat_usage_#{status}"), class: "csat-status csat-#{status.to_s.dasherize}")
  end

  def csat_issue_status_options(selected)
    options = [[l(:label_all), ''], [l(:label_open_issues), 'open'], [l(:label_closed_issues), 'closed']]
    options_for_select(options + IssueStatus.sorted.map { |status| [status.name, status.id.to_s] }, selected)
  end

  def csat_usage_filter_options(selected)
    options = RedmineCsat::UsageReport::FILTERS.map do |filter|
      label = RedmineCsatResponse::RATINGS.key?(filter) ? csat_rating_label(filter) : l("label_csat_state_#{filter}")
      [label, filter]
    end
    options_for_select([[l(:label_all), '']] + options, selected)
  end

  # What needs attention, as sentences. Empty when everything looks right.
  def csat_usage_findings(report, projects_without_module)
    overall = report.overall
    findings = report.setup_problems.map { |problem| l("text_csat_setup_#{problem}") }
    if overall.missed.positive?
      findings << l(:text_csat_finding_missed, missed: overall.missed, due: overall.due)
    end
    if overall.low_response?
      findings << l(:text_csat_finding_low_response, rate: csat_percent(overall.response_rate),
                                                     target: RedmineCsat::UsageSummary::RESPONSE_TARGET)
    end
    unattended = report.poor_without_follow_up
    findings << l(:text_csat_finding_poor, count: unattended) if unattended.positive?
    if report.unconfirmed_count.positive?
      findings << l(:text_csat_finding_unconfirmed, count: report.unconfirmed_count)
    end
    if projects_without_module.any?
      findings << l(:text_csat_finding_no_module, count: projects_without_module.size,
                                                 names: projects_without_module.first(10).map(&:name).join(', ') +
                                                        (projects_without_module.size > 10 ? ', …' : ''))
    end
    findings
  end
end
