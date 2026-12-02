module BBBEvents
  module Events
    RECORDABLE_EVENTS = [
      "participant_join_event",
      "participant_left_event",
      "conversion_completed_event",
      "public_chat_event",
      "participant_status_change_event",
      "participant_talking_event",
      "participant_muted_event",
      "poll_started_record_event",
      "user_responded_to_poll_record_event",
      "add_shape_event",
      "record_status_event",
      "user_connected_to_transfer_event",
      "user_disconnected_from_transfer_event",
      "question_created_event",
      "poll_published_record_event",
    ]

    EMOJI_WHITELIST = %w(away neutral confused sad happy applause thumbsUp thumbsDown)
    RAISEHAND = "raiseHand"
    POLL_PUBLISHED_STATUS = "poll_result"

    private

    # Log a users join.
    def participant_join_event(e)
      intUserId = e['userId']
      extUserId = e['externalUserId']

      # If they don't exist, initialize the user.
      unless @externalUserId.key?(intUserId)
        @externalUserId[intUserId] = extUserId
      end

      # We need to track the user using external userids so that 3rd party
      # integrations will be able to correlate the users with their own data.
      unless @attendees.key?(extUserId)
        @attendees[extUserId] = Attendee.new(e) unless @attendees.key?(extUserId)
      end

      join_ts = Time.at(timestamp_conversion(e.dig("attributes", "timestamp")))

      # Handle updates for re-joining users
      att = @attendees[extUserId]
      att.joins << join_ts
      att.name = e['name'].to_s
      if e['role'] == 'MODERATOR'
        att.moderator = true
      end

      join_2 = {:timestamp => join_ts, :userid => intUserId, :ext_userid => extUserId, :event => :join}

      unless att.sessions.key?(intUserId)
        att.sessions[intUserId] = { :joins => [], :lefts => []}
      end

      att.sessions[intUserId][:joins] << join_2
    end

    # Log a users leave.
    def participant_left_event(e)
      # Leaving the voice conference is recorded under the same event name.
      return participant_left_voice_event(e) if e.dig("attributes", "module") == "VOICE"

      intUserId = e['userId']
      # If the attendee exists, set their leave time.
      if att = @attendees[@externalUserId[intUserId]]
        left_ts = Time.at(timestamp_conversion(e.dig("attributes", "timestamp")))
        att.leaves << left_ts

        extUserId = 'missing'
        if @externalUserId.key?(intUserId)
          extUserId = @externalUserId[intUserId]
        end

        left_2 = {:timestamp => left_ts, :userid => intUserId, :ext_userid => extUserId, :event => :left}
        att.sessions[intUserId][:lefts] << left_2

        record_stop_talking(att, e.dig("attributes", "timestamp"))
      end
    end

    # The user left the voice conference but is still in the meeting.
    def participant_left_voice_event(e)
      return unless attendee = @attendees[@externalUserId[e["participant"]]]

      record_stop_talking(attendee, e.dig("attributes", "timestamp"))
    end

    # Log the uploaded file name.
    def conversion_completed_event(e)
      @files << e["originalFilename"]
    end

    # Log a users public chat message
    def public_chat_event(e)
      intUserId = e['senderId']
      # If the attendee exists, increment their messages.
      if att = @attendees[@externalUserId[intUserId]]
        att.engagement[:chats] += 1
      end
    end

    # Log user status changes.
    def participant_status_change_event(e)
      intUserId = e['userId']

      return unless attendee = @attendees[@externalUserId[intUserId]]
      status = e["status"]
      status_value = e['value']

      if attendee
        # Support new event format
        if status == RAISEHAND && status_value == 'true'
          # Count only raise hand event and not lower hand
          attendee.engagement[:raisehand] += 1
        elsif status == 'reactionEmoji' && status_value != 'none'
          attendee.engagement[:emojis] += 1

        # Support old event format
        elsif  status_value == RAISEHAND
          attendee.engagement[:raisehand] += 1
        elsif EMOJI_WHITELIST.include?(status_value)
          attendee.engagement[:emojis] += 1
        end
      end
    end

    # Log number of speaking events and total talk time.
    def participant_talking_event(e)
      intUserId = e["participant"]

      return unless attendee = @attendees[@externalUserId[intUserId]]

      if e["talking"] == "true"
        attendee.engagement[:talks] += 1
        attendee.recent_talking_time = timestamp_conversion(e.dig("attributes", "timestamp"))
      else
        record_stop_talking(attendee, e.dig("attributes", "timestamp"))
      end
    end

    def record_stop_talking(attendee, timestamp_s)
      return if attendee.recent_talking_time == 0

      attendee.engagement[:talk_time] += timestamp_conversion(timestamp_s) - attendee.recent_talking_time
      attendee.recent_talking_time = 0
    end

    def participant_muted_event(e)
      intUserId = e["participant"]

      return unless attendee = @attendees[@externalUserId[intUserId]]

      # A talk never spans a mute change, in either direction: one still open
      # at an unmute was reported while the user was muted.
      record_stop_talking(attendee, e.dig("attributes", "timestamp"))
    end

    # Log all polls with metadata, options and votes.
    def poll_started_record_event(e)
      id = e["pollId"]

      @polls[id] = Poll.new(e)
      @polls[id].start = Time.at(timestamp_conversion(e.dig("attributes", "timestamp")))
    end

    # Log user responses to polls.
    def user_responded_to_poll_record_event(e)
      intUserId = e['userId']
      poll = @polls[e['pollId']]

      # A typed response poll starts with no options: each distinct answer
      # becomes one, and identical answers share it. Collect them before
      # looking up the attendee, so the answers of secret polls are kept too.
      answer = BBBEvents.text(e["answer"])
      if poll && poll.type == 'R-' && !poll.options.include?(answer)
        poll.options << answer
      end

      return unless attendee = @attendees[@externalUserId[intUserId]]

      if poll
        if poll.type == 'R-'
          poll.votes[@externalUserId[intUserId]] = answer
        else
          poll.votes[@externalUserId[intUserId]] = poll.options[e["answerId"].to_i]
        end
      end

      attendee.engagement[:poll_votes] += 1
    end

    # Log if the poll was published.
    def add_shape_event(e)
      if e["type"] == POLL_PUBLISHED_STATUS
        if poll = @polls[e["id"]]
          poll.published = true
        end
      end
    end

    # Track the periods in which the meeting was being recorded. A start while
    # already recording and a stop while not recording are ignored.
    def record_status_event(e)
      timestamp = Time.at(timestamp_conversion(e.dig("attributes", "timestamp")))
      recording = @recorded_segments.any? && @recorded_segments.last.stop.nil?

      if e["status"] == "true"
        unless recording
          segment = RecordedSegment.new
          segment.start = timestamp
          @recorded_segments << segment
        end
      elsif recording
        @recorded_segments.last.stop = timestamp
      end
    end

    def user_connected_to_transfer_event(e)
      intUserId = e['userId']
      extUserId = e['externalUserId']

      # If they don't exist, initialize the user.
      unless @externalUserId.key?(intUserId)
        @externalUserId[intUserId] = extUserId
      end

      # We need to track the user using external userids so that 3rd party
      # integrations will be able to correlate the users with their own data.
      unless @transfer_attendees.key?(extUserId)
        @transfer_attendees[extUserId] = TransferAttendee.new(e) unless @transfer_attendees.key?(extUserId)
      end

      join_ts = Time.at(timestamp_conversion(e.dig("attributes", "timestamp")))

      # Handle updates for re-joining users
      att = @transfer_attendees[extUserId]
      att.joins << join_ts
      att.name = e['name'].to_s

      join_2 = {:timestamp => join_ts, :userid => intUserId, :ext_userid => extUserId, :event => :join}

      unless att.sessions.key?(intUserId)
        att.sessions[intUserId] = { :joins => [], :lefts => []}
      end

      att.sessions[intUserId][:joins] << join_2
    end

    def user_disconnected_from_transfer_event(e)
      intUserId = e['userId']
      # If the attendee exists, set their leave time.
      if att = @transfer_attendees[@externalUserId[intUserId]]
        left_ts = Time.at(timestamp_conversion(e.dig("attributes", "timestamp")))
        att.leaves << left_ts

        extUserId = 'missing'
        if @externalUserId.key?(intUserId)
          extUserId = @externalUserId[intUserId]
        end

        left_2 = {:timestamp => left_ts, :userid => intUserId, :ext_userid => extUserId, :event => :left}
        att.sessions[intUserId][:lefts] << left_2
      end
    end

    def question_created_event(e)
      intUserId = e['userId']

      return unless attendee = @attendees[@transfer_attendees[intUserId]]

      attendee.engagement[:questions] += 1
    end

    def poll_published_record_event(e)
      unless e["pollId"].nil?
        if poll = @polls[e["pollId"]]
          poll.published = true
        end
      end
    end
  end
end
