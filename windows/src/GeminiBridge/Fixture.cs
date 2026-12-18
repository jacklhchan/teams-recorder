using Microsoft.Playwright;

// Test-only browser page. All requests are intercepted, including navigation.
static class Fixture
{
    public const string Answer = "Summary ready";
    public static Task Install(IBrowserContext browser) => browser.RouteAsync("**/*", route =>
        route.Request.Url != BrowserFlow.Home && route.Request.Url != BrowserFlow.Home + "?menu" ? route.AbortAsync() :
        route.FulfillAsync(new() { ContentType = "text/html; charset=utf-8", Body = """
            <a aria-label="Google Account: Demo (demo@example.org)">Test</a><input type=file hidden><span></span>
            <div contenteditable=true role=textbox></div>
            <button disabled>傳送</button>
            <script>
            const pick = document.querySelector('input'), submit = document.querySelector('button');
            if (location.search === '?menu') {
              pick.remove();
              const add = document.createElement('button');
              add.innerText = 'Add files';
              document.body.append(add);
              add.onclick = () => {
                const upload = document.createElement('button');
                upload.innerText = 'Upload files';
                upload.onclick = () => { document.body.append(pick); pick.click(); };
                document.body.append(upload);
              };
            }
            pick.onchange = () => {
              const f = pick.files[0];
              if (f.size < 15000 || f.size > 18000 || !f.name.endsWith('.mp3')) return;
              document.querySelector('span').innerText = f.name;
              setTimeout(() => submit.disabled = false, 250);
            };
            submit.onclick = () => {
              submit.disabled = true;
              const prompt = document.querySelector('div').innerText;
              if (!prompt.includes('meeting summary') || !prompt.includes('entire response in English')) return;
              const response = document.createElement('model-response');
              response.innerHTML = '<div class="markdown">處理中</div>';
              document.body.append(response);
              setTimeout(() => response.firstChild.innerText = 'Summary ready\n' + prompt.match(/END-[a-f0-9]+/)[0], 1500);
            };
            </script>
            """ }));
}
