module Communicator
  class NotificationPreferences
    MESSAGES = %w[private group voice media file sticker reaction group_reaction].freeze
    CALLS = %w[ring missed].freeze
    GROUP_CALLS = %w[elten notification ring].freeze
    CALL_WINDOWS = %w[elten restore stay].freeze
    THREAD_UPDATES = %w[none messages all].freeze

    def self.call_modes(value, choices)
      # Older profiles store a list of services that explicitly restore Elten.
      # An absent setting must keep tracking Elten even after unrelated saves.
      NETWORKS.keys.to_h do |network|
        mode = if choices == CALL_WINDOWS && value.is_a?(Array)
          value.include?(network) ? "restore" : "stay"
        elsif value.is_a?(Hash)
          value[network]
        end
        [network, choices.include?(mode) ? mode : "elten"]
      end.freeze
    end

    def self.thread_updates(value)
      THREAD_UPDATES.include?(value) ? value : "all"
    end

    def self.preview_networks(value)
      # Older releases saved separate checkboxes. Never disclose a previously
      # hidden network when converting that selection to the global preference.
      value.is_a?(Array) && (NETWORKS.keys - value).empty? ? NETWORKS.keys.freeze : [].freeze
    end

    EXTRA = {
      "whatsapp" => %w[mention reply typing],
      "messenger" => %w[mention reply poll],
      "telegram" => %w[mention reply typing pin poll contact invite video_chat location group_event topic checklist]
    }.freeze

    def self.available(network, beeper: false)
      return MESSAGES + ["linked_reply"] if beeper
      MESSAGES + EXTRA.fetch(network) + CALLS
    end

    def self.all(network)
      available(network) | available(network, beeper: true)
    end

    def self.media_kind(kind)
      case kind
      when "document", "file" then "file"
      when "sticker", "voice" then kind
      else "media"
      end
    end

    def self.bridge_kind(row)
      kind = row["notice_kind"]
      return kind if %w[mention reply poll voice].include?(kind)
      media_kind(row["preview_kind"]) if kind == "media" || MediaInfo::TYPES.include?(row["preview_kind"])
    end

    def self.label(kind, network: nil)
      return Language.text("Someone is typing or recording a voice message in the open conversation") if network == "whatsapp" && kind == "typing"
      {
        "private" => Language.text("Private messages"),
        "group" => Language.text("Group messages"),
        "voice" => Language.text("Voice messages"),
        "media" => Language.text("Photos, videos and other media"),
        "reaction" => Language.text("Reactions to my private messages"),
        "group_reaction" => Language.text("Reactions to my group messages"),
        "mention" => Language.text("Mentions of me"),
        "reply" => Language.text("Replies to my messages"),
        "linked_reply" => Language.text("Replies to messages"),
        "typing" => Language.text("Someone is typing in the open conversation"),
        "pin" => Language.text("Pinned messages"),
        "invite" => Language.text("Being added to a group"),
        "poll" => Language.text("Polls"),
        "contact" => Language.text("A contact joins Telegram"),
        "video_chat" => Language.text("Group voice chats"),
        "file" => Language.text("Files"),
        "sticker" => Language.text("Stickers"),
        "location" => Language.text("Shared locations"),
        "group_event" => Language.text("Group changes"),
        "topic" => Language.text("Group topics"),
        "checklist" => Language.text("Checklists"),
        "ring" => Language.text("Incoming calls"),
        "missed" => Language.text("Missed calls")
      }.fetch(kind)
    end

    attr_reader :enabled, :types

    def initialize(enabled, types)
      @enabled = (NETWORKS.keys & enabled).freeze
      @types = NETWORKS.keys.to_h do |network|
        selected = types[network] if types.is_a?(Hash)
        [network, (self.class.all(network) & Array(selected)).freeze]
      end.freeze
    end

    def self.legacy(messages, calls)
      selected = NETWORKS.keys.to_h do |network|
        kinds = all(network)
        if messages.include?(network) || calls.include?(network)
          kinds &= CALLS unless messages.include?(network)
          kinds -= CALLS unless calls.include?(network)
          # Older versions didn't signal missed calls separately.
          kinds -= ["missed"]
        end
        [network, kinds]
      end
      new(messages | calls, selected)
    end

    def networks_for(calls:)
      @enabled.select do |key|
        (calls ? @types[key] & CALLS : @types[key] - CALLS).any?
      end.freeze
    end

    def allow?(network, kind)
      @enabled.include?(network) && @types.fetch(network).include?(kind)
    end

    def message_kind(chat)
      return "silent" if chat.notice_kind == "silent"
      return "missed" if chat.account.network == "messenger" && chat.notice_kind == "missed"
      if chat.notice_kind && (self.class.all(chat.account.network) - CALLS - %w[reaction group_reaction typing]).include?(chat.notice_kind)
        return chat.notice_kind
      end
      chat.group ? "group" : "private"
    end
  end
end
