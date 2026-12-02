require 'bbbevents/version'

module BBBEvents
  TIME_FORMAT = "%H:%M:%S"
  DATE_FORMAT = "%m/%d/%Y %H:%M:%S"
  UNKNOWN_DATE = "??/??/????"

  def self.format_datetime(time)
    time.strftime('%Y-%m-%dT%H:%M:%S.%L%:z')
  end

  # The text of an element: the XML parser gives numeric text as an Integer
  # and an empty element as an empty Hash.
  def self.text(value)
    value.is_a?(String) || value.is_a?(Integer) ? value.to_s : ""
  end

  def self.parse(events_xml)
    Recording.new(events_xml)
  end
end
