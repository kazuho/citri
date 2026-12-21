module Citri
  # Phase 3 replaces this stub with the full monitor page port.
  module MonitorPage
    def self.monitor_page
      <<~HTML
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8"><title>Citri monitor</title></head>
        <body>
        <h1>Citri monitor</h1>
        <pre id="snapshot">loading…</pre>
        <script>
          setInterval(() => {
            fetch('metrics?all_requests=true').then(r => r.text())
              .then(t => { document.getElementById('snapshot').textContent = t; });
          }, 1000);
        </script>
        </body>
        </html>
      HTML
    end
  end
end
