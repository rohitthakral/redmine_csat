# frozen_string_literal: true

require_relative '../test_helper'

class RedmineCsatSurveyDispatcherTest < ActiveSupport::TestCase
  include RedmineCsatTestHelper
  fixtures(*CSAT_FIXTURES)

  setup do
    configure_csat
    enable_csat
    ActionMailer::Base.deliveries.clear
  end

  test 'closing an issue sends one survey to the customer-role author' do
    close_issue(Issue.find(1))

    request = RedmineCsatRequest.find_by(issue_id: 1)
    assert request
    assert request.delivered?
    assert_equal User.find(2), request.customer_user
    assert_equal 1, ActionMailer::Base.deliveries.size

    mail = ActionMailer::Base.deliveries.last
    assert_equal ['jsmith@somenet.foo'], mail.to
    assert_equal 'auto-generated', mail['Auto-Submitted'].to_s
    assert_includes mail.text_part.body.to_s, '/csat/v/'
  end

  test 'survey links respect the host name and sub-path setting' do
    with_settings host_name: 'example.net/redmine', protocol: 'https' do
      close_issue(Issue.find(1))
    end
    assert_includes ActionMailer::Base.deliveries.last.text_part.body.to_s, 'https://example.net/redmine/csat/v/'
  end

  test 'closing the issue again does not send a second survey' do
    issue = Issue.find(1)
    close_issue(issue)
    issue.reload.update_columns(status_id: 1)
    close_issue(issue)

    assert_equal 1, RedmineCsatRequest.where(issue_id: 1).count
    assert_equal 1, ActionMailer::Base.deliveries.size
  end

  test 'a failed delivery removes the request so the issue and email are not blocked' do
    RedmineCsatMailer.stubs(:survey).raises(RuntimeError, 'SMTP is down')
    result = RedmineCsat::SurveyDispatcher.new(Issue.find(1).tap { |i| i.status_id = 5 }).call
    assert_equal 'delivery_failed', result.reason
    refute RedmineCsatRequest.exists?(issue_id: 1)
    RedmineCsatMailer.unstub(:survey)

    configure_csat('cooldown_days' => '14')
    issue = Issue.find(1)
    issue.status_id = 5
    assert_kind_of RedmineCsatRequest, RedmineCsat::SurveyDispatcher.new(issue).call
  end

  test 'a stale undelivered request is replaced' do
    create_csat_request(delivered_at: nil, sent_at: 2.hours.ago)
    issue = Issue.find(1)
    issue.status_id = 5

    result = RedmineCsat::SurveyDispatcher.new(issue).call

    assert_kind_of RedmineCsatRequest, result
    assert_equal 1, RedmineCsatRequest.where(issue_id: 1).count
    assert result.reload.delivered?
  end

  test 'cooldown suppresses other issues for the same email' do
    configure_csat('cooldown_days' => '14')
    create_csat_request(issue: Issue.find(3), raw_token: 'other')
    issue = Issue.find(1)
    issue.status_id = 5

    assert_equal 'cooldown_active', RedmineCsat::SurveyDispatcher.new(issue).call.reason
  end

  test 'falls back to an owner-email custom field' do
    field = IssueCustomField.create!(name: 'owner-email', field_format: 'string', is_for_all: true,
                                     tracker_ids: Tracker.pluck(:id))
    configure_csat('customer_role_id' => '', 'owner_email_custom_field_ids' => ['', field.id.to_s])
    issue = Issue.find(1)
    issue.custom_field_values = { field.id.to_s => 'not-an-email; Owner@Example.com' }
    issue.save!
    issue.status_id = 5

    request = RedmineCsat::SurveyDispatcher.new(issue).call

    assert_kind_of RedmineCsatRequest, request
    assert_equal 'owner@example.com', request.recipient_email_normalized
    assert_nil request.customer_user
  end

  test 'several owner-email fields are checked in custom field order' do
    first = IssueCustomField.create!(name: 'owner-email', field_format: 'string', is_for_all: true,
                                     tracker_ids: Tracker.pluck(:id))
    second = IssueCustomField.create!(name: 'contact-email', field_format: 'string', is_for_all: true,
                                      tracker_ids: Tracker.pluck(:id))
    configure_csat('customer_role_id' => '', 'owner_email_custom_field_ids' => [second.id.to_s, first.id.to_s])
    issue = Issue.find(1)
    issue.custom_field_values = { first.id.to_s => 'not an address', second.id.to_s => 'contact@example.com' }
    issue.save!
    issue.status_id = 5

    assert_equal 'contact@example.com', RedmineCsat::SurveyDispatcher.new(issue).call.recipient_email_normalized

    issue = Issue.find(1)
    issue.custom_field_values = { first.id.to_s => 'owner@example.com' }
    issue.save!
    RedmineCsatRequest.delete_all
    issue.status_id = 5

    assert_equal 'owner@example.com', RedmineCsat::SurveyDispatcher.new(issue).call.recipient_email_normalized
  end

  test 'the single owner-email field saved before 0.2.0 still works' do
    field = IssueCustomField.create!(name: 'owner-email', field_format: 'string', is_for_all: true,
                                     tracker_ids: Tracker.pluck(:id))
    configure_csat('customer_role_id' => '', 'owner_email_custom_field_id' => field.id.to_s)
    assert_equal [field.id], RedmineCsat::Settings.owner_email_custom_field_ids

    configure_csat('owner_email_custom_field_id' => '', 'owner_email_custom_field_ids' => [''])
    assert_empty RedmineCsat::Settings.owner_email_custom_field_ids
  end

  test 'only the selected trackers are surveyed' do
    issue = Issue.find(1)
    other_tracker = Tracker.where.not(id: issue.tracker_id).first
    configure_csat('trigger_tracker_ids' => ['', other_tracker.id.to_s])
    issue.status_id = 5
    assert_equal 'tracker_not_configured', RedmineCsat::SurveyDispatcher.new(issue).call.reason

    configure_csat('trigger_tracker_ids' => ['', issue.tracker_id.to_s])
    assert_kind_of RedmineCsatRequest, RedmineCsat::SurveyDispatcher.new(issue).call
  end

  test 'every tracker is surveyed when none is selected' do
    configure_csat('trigger_tracker_ids' => [''])
    close_issue(Issue.find(1))
    assert RedmineCsatRequest.exists?(issue_id: 1)
  end

  test 'no survey is sent until the minimum time is logged' do
    TimeEntry.where(issue_id: 1).delete_all
    configure_csat('minimum_time_logged_hours' => '1.5')
    issue = Issue.find(1)
    issue.status_id = 5
    assert_equal 'insufficient_time_logged', RedmineCsat::SurveyDispatcher.new(issue).call.reason

    log_time(issue, 1.0)
    assert_equal 'insufficient_time_logged', RedmineCsat::SurveyDispatcher.new(issue).call.reason

    log_time(issue, 0.5)
    assert_kind_of RedmineCsatRequest, RedmineCsat::SurveyDispatcher.new(issue).call
  end

  test 'closing an issue with no time logged sends nothing when time is required' do
    TimeEntry.where(issue_id: 1).delete_all
    configure_csat('minimum_time_logged_hours' => '0.25')
    close_issue(Issue.find(1))
    refute RedmineCsatRequest.exists?(issue_id: 1)
    assert_empty ActionMailer::Base.deliveries
  end

  test 'a minimum of 0 sends surveys whatever the time logged' do
    TimeEntry.where(issue_id: 1).delete_all
    configure_csat('minimum_time_logged_hours' => '0')
    close_issue(Issue.find(1))
    assert RedmineCsatRequest.exists?(issue_id: 1)
  end

  test 'minimum time logged accepts whole and decimal values' do
    {
      '2' => 2.0, '0.5' => 0.5, '1,75' => 1.75, ' 3 ' => 3.0,
      '' => 0.0, 'abc' => 0.0, '-1' => 0.0, nil => 0.0
    }.each do |input, expected|
      configure_csat('minimum_time_logged_hours' => input)
      assert_equal expected, RedmineCsat::Settings.minimum_time_logged_hours, "input #{input.inspect}"
    end
  end

  test 'nothing is sent when the project module is disabled' do
    Project.find(1).disable_module!(:redmine_csat)
    close_issue(Issue.find(1))
    refute RedmineCsatRequest.exists?(issue_id: 1)
  end

  private

  def log_time(issue, hours)
    TimeEntry.new(
      project: issue.project, issue: issue, user: User.find(2), author: User.find(2),
      activity: TimeEntryActivity.first, hours: hours, spent_on: Date.current
    ).save!(validate: false)
  end
end
