# frozen_string_literal: true

module RedmineCsat
  # Works out who should receive the survey for an issue.
  #
  # 1. A single active user directly related to the issue (author, assignee or
  #    watcher) who has the configured customer role. The author wins a tie.
  # 2. Otherwise, the first valid address in the configured issue custom field.
  class CustomerResolver
    Result = Struct.new(:email, :user, :source, keyword_init: true)

    def initialize(issue)
      @issue = issue
    end

    def call
      user = customer_user
      return Result.new(email: user.mail.strip, user: user, source: 'customer-role') if user&.mail.present?

      email = owner_email
      email ? Result.new(email: email, user: nil, source: 'owner-email') : nil
    end

    private

    attr_reader :issue

    def customer_user
      role_id = Settings.role_id
      return unless role_id

      candidates = [issue.author, issue.assigned_to].compact
      candidates.concat(issue.watcher_users.to_a) if issue.respond_to?(:watcher_users)
      eligible = candidates.uniq.select do |user|
        user.is_a?(User) && !user.is_a?(AnonymousUser) && user.active? &&
          user.roles_for_project(issue.project).any? { |role| role.id == role_id }
      end
      return eligible.first if eligible.one?

      eligible.include?(issue.author) ? issue.author : nil
    end

    # The configured fields are checked in the order they appear in Redmine's
    # custom field list. A field may hold several addresses separated by
    # commas, semicolons or whitespace. The first valid address found is used.
    def owner_email
      field_ids = Settings.owner_email_custom_field_ids
      return if field_ids.empty?

      ordered_ids = IssueCustomField.where(id: field_ids).sorted.pluck(:id)
      # A field that allows multiple values has several custom values.
      values = issue.custom_values.group_by(&:custom_field_id)
      ordered_ids.each do |field_id|
        address = first_valid_address(values.fetch(field_id, []).map(&:value))
        return address if address
      end
      nil
    end

    def first_valid_address(raw_values)
      raw_values.flat_map { |value| value.to_s.split(/[\s,;]+/) }
                .map(&:strip)
                .find { |candidate| EmailNormalizer.call(candidate) }
    end
  end
end
