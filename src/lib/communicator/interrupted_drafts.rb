# frozen_string_literal: true

module Communicator
  module InterruptedDrafts
    DraftTarget = Data.define(:account, :title, :group) do
      def self.for(chat) = new(chat.account, chat.title, chat.group)

      def matches?(chat)
        chat && account == chat.account && title == chat.title && group == chat.group && chat.writable?
      end
    end

    def draft_revision(network) = @draft_revisions[network]

    def draft_networks
      (@drafts.keys | @interrupted_drafts.keys | @voice_drafts.keys).map(&:first).uniq
    end

    def save_interrupted_draft(chat, text, revision:, session:)
      key = chat.key
      network = key.first
      return unless session == session_revision && revision == draft_revision(network) && @session
      current = @inbox.chats[key]
      if current
        save_draft(key, text) if DraftTarget.for(chat).matches?(current)
      elsif @missing_draft_accounts.include?(chat.account) || interrupted_connection?(network)
        store_interrupted_draft(chat, text)
      end
    end

    private

    def interrupted_connection?(network)
      connection_failure(network) == :offline || @resumes[network]&.pending?
    end

    def store_interrupted_draft(chat, text)
      @drafts.delete(chat.key)
      if text.empty?
        @interrupted_drafts.delete(chat.key)
      else
        @interrupted_drafts[chat.key] = [DraftTarget.for(chat), text.dup]
      end
    end

    def suspend_drafts(networks)
      known = @inbox.known_chats
      @drafts.keys.each do |key|
        next unless networks.include?(key.first) && known[key]
        store_interrupted_draft(known[key], @drafts[key])
      end
    end

    def reconcile_drafts(previous, result)
      @missing_draft_accounts |= result.missing_accounts
      @missing_draft_accounts -= result.chats.map(&:account) unless @missing_draft_accounts.empty?
      unless @missing_draft_accounts.empty?
        @drafts.keys.each do |key|
          chat = previous[key]
          store_interrupted_draft(chat, @drafts[key]) if chat && @missing_draft_accounts.include?(chat.account)
        end
      end
      known = @inbox.known_chats
      removed = @drafts.reject! do |key, _|
        current = known[key]
        !current || !current.same_thread?(previous[key])
      end
      @inbox.invalidate if removed
      @interrupted_drafts.delete_if do |key, (target, text)|
        current = @inbox.chats[key]
        next false unless current
        save_draft(key, text) if target.matches?(current) && !@drafts.key?(key)
        true
      end
    end

    def clear_retained_drafts(networks = NETWORKS.keys, keep_account: nil)
      networks.each { |network| @draft_revisions[network] += 1 } unless keep_account
      @missing_draft_accounts.delete_if { |account| networks.include?(account.network) && account != keep_account }
      @interrupted_drafts.delete_if do |key, (target, _)|
        networks.include?(key.first) && target.account != keep_account
      end
      @voice_drafts.delete_if do |key, (recording, _, target)|
        next false unless networks.include?(key.first) && target.account != keep_account
        recording.close
        true
      end
    end
  end
end
