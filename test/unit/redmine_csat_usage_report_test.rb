# frozen_string_literal: true

require_relative '../test_helper'

class RedmineCsatUsageReportTest < ActiveSupport::TestCase
  include RedmineCsatTestHelper
  fixtures(*CSAT_FIXTURES)

  setup do
    configure_csat
    enable_csat
    User.current = User.find(1)
    ActionMailer::Base.deliveries.clear
  end

  teardown { User.current = nil }

  def report(**options)
    RedmineCsat::UsageReport.new([Project.find(1)], **options)
  end

  def reasons
    report.skipped_by_reason.transform_values { |issues| issues.map(&:id) }
  end

  # Finishes an issue without the plugin reacting, as if CSAT were off.
  def close_silently(issue)
    RedmineCsat::SurveyDispatcher.any_instance.stubs(:call).returns(nil)
    close_issue(issue)
    RedmineCsat::SurveyDispatcher.any_instance.unstub(:call)
  end

  test 'a finished issue with a delivered survey is covered' do
    close_issue(Issue.find(1))

    assert_equal 100.0, report.overall.coverage
    assert_empty reasons
    assert_equal :working, report.status
  end

  test 'a finished issue whose survey was never sent is a problem' do
    close_silently(Issue.find(1))

    assert_equal({ 'not_sent' => [1] }, reasons)
    assert_equal :not_sending, report.status
  end

  test 'a finished issue without a customer address is a problem' do
    configure_csat('customer_role_id' => '3')
    close_issue(Issue.find(1))

    assert_equal({ 'customer_not_found' => [1] }, reasons)
    assert_equal 1, report.overall.missed
  end

  test 'issues held back by a configured rule are not problems' do
    { 'tracker_not_configured' => { 'trigger_tracker_ids' => ['3'] },
      'insufficient_time_logged' => { 'minimum_time_logged_hours' => '500' },
      'issue_too_young' => { 'minimum_issue_age_hours' => '100000' } }.each do |reason, settings|
      configure_csat(settings)
      close_issue(Issue.find(1))
      assert_equal({ reason => [1] }, reasons)
      assert_equal 0, report.overall.missed
      assert_equal :nothing_due, report.status
      Issue.find(1).update_columns(status_id: 1)
    end
  end

  test 'time logged after the issue was finished does not count' do
    TimeEntry.where(issue_id: 1).delete_all
    configure_csat('minimum_time_logged_hours' => '1')
    close_issue(Issue.find(1))
    entry = TimeEntry.new(project_id: 1, issue_id: 1, hours: 5, user: User.find(2), author: User.find(2),
                          activity: TimeEntryActivity.first, spent_on: Date.current)
    entry.save!(validate: false)
    entry.update_columns(created_on: 1.minute.from_now)
    assert_equal ['insufficient_time_logged'], reasons.keys
  end

  test 'an issue in the cooldown period is not a problem' do
    configure_csat('cooldown_days' => '14')
    create_csat_request(issue: Issue.find(3), sent_at: 2.days.ago)
    close_issue(Issue.find(1))

    assert_equal({ 'cooldown_active' => [1] }, reasons)
  end

  test 'an unconfirmed email is a problem and not a sent survey' do
    close_silently(Issue.find(1))
    create_csat_request(delivered_at: nil, sent_at: 2.hours.ago)

    assert_equal ['delivery_unconfirmed'], reasons.keys
    assert_equal 1, report.unconfirmed_count
    assert_equal 0, report.overall.sent
  end

  test 'issues finished before the first survey are not counted' do
    close_silently(Issue.find(1))
    Journal.where(journalized_id: 1).update_all(created_on: 20.days.ago)
    create_csat_request(issue: Issue.find(3), sent_at: 10.days.ago)

    assert_equal 0, report.overall.finished
  end

  test 'separates awaiting, expired and submitted surveys' do
    configure_csat('link_validity_days' => '30')
    create_csat_response(create_csat_request(raw_token: 'a', sent_at: 40.days.ago), rating: 1)
    create_csat_request(issue: Issue.find(2), raw_token: 'b', sent_at: 40.days.ago)
    create_csat_request(issue: Issue.find(3), raw_token: 'c')

    overall = report.overall
    assert_equal [3, 1, 1, 1], [overall.sent, overall.submitted, overall.awaiting, overall.expired]
    assert_equal 1.0, overall.average_rating
    assert_equal 1, report.poor_without_follow_up
    assert_equal [2], report.survey_requests('expired').map(&:issue_id)
    assert_equal [3], report.survey_requests('awaiting').map(&:issue_id)
    assert_equal 2, report.by_month.size
  end

  test 'few answers are only judged on enough settled surveys' do
    old = RedmineCsat::UsageSummary::Survey.new(sent_at: 10.days.ago)
    recent = RedmineCsat::UsageSummary::Survey.new(sent_at: 1.hour.ago)

    assert_equal :working, RedmineCsat::UsageSummary.new([old] * 4 + [recent] * 10).status
    assert_equal :low_response, RedmineCsat::UsageSummary.new([old] * 5).status
  end

  test 'the end date is included' do
    create_csat_request
    today = User.current.today
    assert_equal 1, report(from: today, to: today).overall.sent
    assert_equal 0, report(to: today - 1).overall.sent
  end

  test 'the automatic rating setting is reported without marking surveys as stopped' do
    configure_csat('auto_submit_vote' => '1')
    close_issue(Issue.find(1))
    assert_equal [:auto_submit], report.setup_problems
    assert_equal :working, report.status
  end
end
