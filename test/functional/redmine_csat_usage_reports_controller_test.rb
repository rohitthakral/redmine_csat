# frozen_string_literal: true

require_relative '../test_helper'

class RedmineCsatUsageReportsControllerTest < Redmine::ControllerTest
  include RedmineCsatTestHelper
  fixtures(*CSAT_FIXTURES)

  setup do
    configure_csat
    enable_csat
    Role.find(1).add_permission!(:view_csat_usage_report)
    @request.session[:user_id] = 2 # Manager in project 1

    create_csat_response(create_csat_request(raw_token: 'a'), comment: 'Lovely')
    create_csat_request(issue: Issue.find(2), raw_token: 'b')
  end

  def assert_surveys_sent(count)
    assert_equal count.to_s, css_select('.csat-tile strong').first.text
  end

  test 'a project manager sees the figures and the page ends at the project table' do
    get :index

    assert_response :success
    assert_select '#csat-usage-projects tbody tr', 1
    assert_surveys_sent 2
    assert_equal 'Projects', css_select('#content h3').last.text
    assert_select '.csat-tile', text: /50\.0%\s*Response rate/
  end

  test 'users without the permission are refused' do
    Role.find(1).remove_permission!(:view_csat_usage_report)
    get :index
    assert_response 403
  end

  test 'the top bar link is only shown to those who can open the report' do
    @controller = ProjectsController.new
    get :show, params: { id: 1 }
    assert_select '#top-menu a.redmine-csat-usage', 1

    Role.find(1).remove_permission!(:view_csat_usage_report)
    get :show, params: { id: 1 }
    assert_select 'a.redmine-csat-usage', 0
  end

  test 'the older report permission does not open this report' do
    Role.find(1).remove_permission!(:view_csat_usage_report)
    Role.find(1).add_permission!(:view_csat_reports)
    get :index
    assert_response 403
  end

  test 'a manager does not see projects they do not manage' do
    enable_csat(Project.find(3))
    create_csat_request(issue: Issue.find(5), raw_token: 'other')

    get :index
    assert_select '#csat-usage-projects tbody tr', 1
    assert_surveys_sent 2

    get :index, params: { project: Project.find(3).identifier }
    assert_response 404
  end

  test 'an administrator sees every project and those without the module' do
    enable_csat(Project.find(3))
    @request.session[:user_id] = 1

    get :index

    assert_response :success
    assert_select '#csat-usage-projects tbody tr', 3 # two projects and the total
    assert_select '#csat-usage-verdict', text: /do not have the Customer satisfaction module/
  end

  test 'issues the user cannot see are left out' do
    Issue.find(2).update_columns(is_private: true, author_id: 1, assigned_to_id: nil)
    Role.find(1).update!(issues_visibility: 'own')
    get :index
    assert_surveys_sent 1
  end

  test 'the project table counts each rating and the surveys waiting for a reply' do
    create_csat_response(create_csat_request(issue: Issue.find(3), raw_token: 'c'), rating: RedmineCsatResponse::POOR)
    get :index
    cells = css_select('#csat-usage-projects tbody tr:first-child td').map { |cell| cell.text.strip }
    assert_equal %w[3 1 0 1 1 0], cells[1..6] # total, Great, OK, Poor, waiting, expired
  end

  test 'filters the whole report by ticket status' do
    Issue.find(2).update_columns(status_id: 5)
    { '5' => 1, 'closed' => 1, 'open' => 1, '' => 2, 'bogus' => 2 }.each do |status, count|
      get :index, params: { issue_status: status }
      assert_response :success
      assert_surveys_sent count
    end
  end

  test 'the rating filter only keeps projects that have such a survey' do
    enable_csat(Project.find(3))
    create_csat_request(issue: Issue.find(5), raw_token: 'other')
    @request.session[:user_id] = 1

    get :index, params: { show: 'great' }
    assert_select '#csat-usage-projects tbody tr', 1
    get :index, params: { show: 'poor' }
    assert_select '#csat-usage-projects', 0
  end

  test 'the period defaults to 90 days and an empty date removes the limit' do
    RedmineCsatRequest.find_by(issue_id: 2).update_columns(sent_at: 200.days.ago)
    get :index
    assert_surveys_sent 1
    get :index, params: { from: '', to: '' }
    assert_surveys_sent 2
  end

  test 'works with no surveys and incomplete settings' do
    RedmineCsatRequest.destroy_all
    configure_csat('customer_role_id' => '', 'trigger_status_ids' => [])
    get :index
    assert_response :success
    assert_select '#csat-usage-verdict li', minimum: 2
    assert_select '.csat-not-sending'
  end
end
