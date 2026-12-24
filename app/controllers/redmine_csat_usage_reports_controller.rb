# frozen_string_literal: true

# Cross-project report for project managers and administrators: how many
# surveys were sent, what customers answered, and whether CSAT is being used
# properly.
class RedmineCsatUsageReportsController < ApplicationController
  DEFAULT_PERIOD_DAYS = 90

  menu_item :redmine_csat_usage

  before_action :authorize_global
  before_action :load_filters

  helper :redmine_csat_usage_reports

  def index
    @report = RedmineCsat::UsageReport.new(@selected_project ? [@selected_project] : @projects,
                                            from: @from, to: @to, issue_status: @issue_status)
    @projects_without_module = projects_without_module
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
end
