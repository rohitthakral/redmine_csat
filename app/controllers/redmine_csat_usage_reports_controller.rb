# frozen_string_literal: true

# Cross-project report for project managers and administrators (HTML and CSV):
# which survey emails were sent, what customers answered, and whether CSAT is
# being used properly.
class RedmineCsatUsageReportsController < ApplicationController
  DEFAULT_PERIOD_DAYS = 90

  menu_item :redmine_csat_usage

  before_action :authorize_global
  before_action :load_filters

  helper :redmine_csat_usage_reports

  def index
    @report = RedmineCsat::UsageReport.new(@selected_project ? [@selected_project] : @projects,
                                            from: @from, to: @to, issue_status: @issue_status)
    surveys = @report.survey_requests(@show)
                     .preload(:issue, :customer_user, csat_response: :follow_up_issue)

    respond_to do |format|
      format.html do
        @survey_count = surveys.count
        @survey_pages = Paginator.new(@survey_count, per_page_option, params['page'])
        @surveys = surveys.limit(@survey_pages.per_page).offset(@survey_pages.offset).to_a
        @projects_without_module = projects_without_module
      end
      format.csv do
        send_data(surveys_to_csv(surveys), type: 'text/csv; header=present', filename: 'csat-surveys.csv')
      end
    end
  end

  private

  def load_filters
    @projects = Project.where(Project.allowed_to_condition(User.current, :view_csat_usage_report)).sorted.to_a
    if params[:project].present?
      @selected_project = @projects.find { |project| project.identifier == params[:project] }
      return render_404 unless @selected_project
    end
    # An empty date is a choice (no limit); a missing one gets the default.
    @from = params.key?(:from) ? parse_date(params[:from]) : User.current.today - DEFAULT_PERIOD_DAYS
    @to = parse_date(params[:to])
    @issue_status = params[:issue_status] if issue_status_filter?(params[:issue_status])
    @show = params[:show] if RedmineCsat::UsageReport::FILTERS.include?(params[:show])
  end

  def issue_status_filter?(value)
    %w[open closed].include?(value) || IssueStatus.exists?(id: value.to_s)
  end

  def projects_without_module
    return [] unless User.current.admin? && @selected_project.nil?

    Project.active.where.not(id: EnabledModule.where(name: 'redmine_csat').select(:project_id)).sorted.to_a
  end

  def parse_date(value)
    Date.iso8601(value.to_s) if value.present?
  rescue ArgumentError
    nil
  end

  def surveys_to_csv(surveys)
    helper = view_context
    Redmine::Export::CSV.generate(encoding: params[:encoding]) do |csv|
      csv << [l(:field_project), l(:field_issue), l(:field_subject), l(:field_csat_customer), l(:field_mail),
              l(:field_csat_sent_on), l(:field_status), l(:field_csat_rating), l(:field_comments),
              l(:field_csat_responded_on), l(:field_csat_follow_up_issue)]
      surveys.each do |survey|
        response = survey.csat_response
        csv << [survey.issue.project.name, survey.issue_id, survey.issue.subject, survey.customer_user&.name,
                survey.recipient_email, format_time(survey.sent_at), helper.csat_survey_state_label(survey),
                (helper.csat_rating_label(response.rating_name) if response), response&.comment,
                (format_time(response.responded_at) if response), response&.follow_up_issue_id]
               .map { |value| csv_safe(value) }
      end
    end
  end

  # Customers write some of this text, so stop spreadsheets reading it as a formula.
  def csv_safe(value)
    value.is_a?(String) && value.match?(/\A[=+\-@\t\r]/) ? "'#{value}" : value
  end
end
