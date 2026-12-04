(function () {
  "use strict";
  const rootData = JSON.parse(document.getElementById("report-data").textContent);
  const workforceGroups = rootData.workforceGroups || [];
  const requestedGroup = new URLSearchParams(location.search).get("group");
  const selectedGroup = workforceGroups.find(group => group.id === requestedGroup);
  const data = selectedGroup?.analysis || rootData;
  const summary = data.summary || {};
  const executive = data.executive || {};
  const esc = value => String(value ?? "").replace(/[&<>"']/g, ch => ({
    "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"
  }[ch]));
  const num = value => Number(value || 0).toLocaleString();
  const pct = value => `${Number(value || 0).toFixed(1)}%`;
  const shortNum = value => new Intl.NumberFormat(undefined,{notation:"compact",maximumFractionDigits:1}).format(Number(value || 0));
  const duration = value => Number(value || 0) >= 1000 ? `${(Number(value)/1000).toFixed(1)}s` : `${num(value)}ms`;
  const dateLabel = value => new Date(`${value}T00:00:00Z`).toLocaleDateString(undefined,{day:"numeric",month:"short"});
  const byId = id => document.getElementById(id);

  if (workforceGroups.length) {
    const picker=byId("scope-picker");
    const select=byId("workforce-scope");
    picker.hidden=false;
    select.innerHTML=`<option value="">Entire organization</option>${workforceGroups.map(group=>
      `<option value="${esc(group.id)}"${group.id===requestedGroup?" selected":""}>${esc(group.displayName)} (${num(group.memberCount)})</option>`
    ).join("")}`;
    select.addEventListener("change",event=>{
      const url=new URL(location.href);
      if(event.target.value)url.searchParams.set("group",event.target.value);
      else url.searchParams.delete("group");
      location.href=url.href;
    });
  }

  const tabs = Array.from(document.querySelectorAll(".tab"));
  tabs.forEach((button, index) => {
    button.addEventListener("click", () => {
      tabs.forEach(tab => {
        const selected = tab === button;
        tab.classList.toggle("active", selected);
        tab.setAttribute("aria-selected", String(selected));
      });
      document.querySelectorAll(".panel").forEach(panel => panel.classList.toggle("active", panel.id === button.dataset.tab));
      byId(button.dataset.tab).querySelector("h2")?.focus({preventScroll:true});
      const tabUrl=new URL(location.href);
      tabUrl.hash=button.dataset.tab;
      history.replaceState(null, "", tabUrl.href);
    });
    button.addEventListener("keydown", event => {
      if (!["ArrowLeft","ArrowRight","Home","End"].includes(event.key)) return;
      event.preventDefault();
      const target = event.key === "Home" ? 0
        : event.key === "End" ? tabs.length - 1
        : (index + (event.key === "ArrowRight" ? 1 : -1) + tabs.length) % tabs.length;
      tabs[target].focus();
      tabs[target].click();
    });
  });

  function kpi(value, label, tone) {
    return `<article class="kpi ${tone || ""}"><div class="value">${esc(value)}</div><div class="label">${esc(label)}</div></article>`;
  }
  function experienceKpi(value, label, detail, tone) {
    return `<article class="kpi ${tone || ""}"><div class="value">${esc(value)}</div><div class="label">${esc(label)}<strong>${esc(detail)}</strong></div></article>`;
  }
  byId("window-label").textContent = `${summary.windowDays || 0}-day evidence`;
  byId("kpis").innerHTML = [
    kpi(pct(summary.activeAdoption), `Active-user adoption: ${num(summary.activeWithPasskey)} of ${num(summary.activeUsers)}`, "primary"),
    kpi(num(summary.activeWithPasskey), "Active users currently registered", "good"),
    kpi(num(Math.max(0,(summary.activeUsers || 0) - (summary.activeWithPasskey || 0))), "Active users still to register", "warn"),
    kpi(num(summary.registeredLast30Days), "New active-user registrations in 30 days"),
    kpi(num(summary.usersToTarget), `Additional users needed for ${summary.targetPercent || 90}%`, summary.usersToTarget ? "warn" : "good")
  ].join("");

  function table(headers, rows, classes) {
    if (!rows.length) return '<p class="empty">No evidence was collected for this section.</p>';
    return `<div class="table-wrap"><table><thead><tr>${headers.map(h => `<th>${esc(h)}</th>`).join("")}</tr></thead><tbody>${
      rows.map(row => `<tr>${row.map((cell, i) => `<td class="${classes?.[i] || ""}">${cell}</td>`).join("")}</tr>`).join("")
    }</tbody></table></div>`;
  }

  function svgLineChart(points, definitions, options) {
    if (!points.length) return '<p class="empty">No timeline evidence is available.</p>';
    const width=920,height=350,left=58,right=54,top=28,bottom=52;
    const innerW=width-left-right,innerH=height-top-bottom;
    const yMax=Math.max(options.yMax || 0,1);
    const x=i=>left+(points.length===1?innerW/2:i*innerW/(points.length-1));
    const y=v=>top+innerH-(Math.max(0,Math.min(yMax,Number(v||0)))/yMax)*innerH;
    const tickCount=5;
    const grid=Array.from({length:tickCount+1},(_,i)=>{
      const value=yMax*i/tickCount, yy=y(value);
      return `<line x1="${left}" y1="${yy}" x2="${width-right}" y2="${yy}" stroke="#d7e1ed" stroke-width="1"/><text x="${left-10}" y="${yy+4}" text-anchor="end" fill="#60708c" font-size="12">${esc(options.formatY(value))}</text>`;
    }).join("");
    const labelEvery=Math.max(1,Math.ceil(points.length/6));
    const xLabels=points.map((point,i)=>{
      if(i%labelEvery!==0 && i!==points.length-1)return "";
      return `<text x="${x(i)}" y="${height-18}" text-anchor="middle" fill="#60708c" font-size="12">${esc(dateLabel(point.date))}</text>`;
    }).join("");
    const paths=definitions.map(def=>{
      const coords=points.map((p,i)=>`${x(i)},${y(p[def.key])}`).join(" ");
      const end=points[points.length-1], ex=x(points.length-1), ey=y(end[def.key]);
      return `<polyline points="${coords}" fill="none" stroke="${def.color}" stroke-width="4" stroke-linejoin="round" stroke-linecap="round"/><g fill="${def.color}">${points.map((p,i)=>`<circle cx="${x(i)}" cy="${y(p[def.key])}" r="${points.length>35?2:3}"/>`).join("")}</g><text x="${ex-2}" y="${Math.max(16,ey-10)}" text-anchor="end" fill="${def.color}" font-size="15" font-weight="800">${esc(def.format(end[def.key]))}</text>`;
    }).join("");
    return `<svg viewBox="0 0 ${width} ${height}" role="img" aria-label="${esc(options.label)}"><g>${grid}${xLabels}${paths}</g></svg>`;
  }

  function svgBarChart(points, key, color, label) {
    if (!points.length) return '<p class="empty">No registration velocity evidence is available.</p>';
    const width=760,height=290,left=50,right=24,top=22,bottom=48;
    const innerW=width-left-right,innerH=height-top-bottom;
    const max=Math.max(...points.map(p=>Number(p[key]||0)),1);
    const gap=3,barW=Math.max(2,innerW/points.length-gap);
    const labelEvery=Math.max(1,Math.ceil(points.length/5));
    const grid=[0,.25,.5,.75,1].map(r=>{
      const yy=top+innerH-innerH*r;
      return `<line x1="${left}" y1="${yy}" x2="${width-right}" y2="${yy}" stroke="#d7e1ed"/><text x="${left-8}" y="${yy+4}" text-anchor="end" fill="#60708c" font-size="11">${shortNum(max*r)}</text>`;
    }).join("");
    const bars=points.map((p,i)=>{
      const value=Number(p[key]||0),h=value/max*innerH,x=left+i*innerW/points.length,y=top+innerH-h;
      const xlabel=(i%labelEvery===0||i===points.length-1)?`<text x="${x+barW/2}" y="${height-17}" text-anchor="middle" fill="#60708c" font-size="11">${esc(dateLabel(p.date))}</text>`:"";
      return `<rect x="${x}" y="${y}" width="${barW}" height="${Math.max(1,h)}" rx="3" fill="${color}"><title>${esc(dateLabel(p.date))}: ${num(value)}</title></rect>${xlabel}`;
    }).join("");
    return `<svg viewBox="0 0 ${width} ${height}" role="img" aria-label="${esc(label)}">${grid}${bars}</svg>`;
  }

  const activeSeries=executive.activeSeries || [];
  const allSeries=executive.allSeries || [];
  const maxChartDays=Math.max(1,Number(summary.windowDays || 1));
  const minChartDays=Math.min(maxChartDays,Math.max(7,Number(executive.grainDays || 1)));
  const chartRange=byId("chart-days");
  chartRange.min=String(minChartDays);
  chartRange.max=String(maxChartDays);
  chartRange.step="1";
  chartRange.value=String(maxChartDays);
  const presetValues=[30,60,90,180].filter((value,index,array)=>value<maxChartDays&&array.indexOf(value)===index);
  byId("range-presets").innerHTML=[...presetValues.map(value=>`<button type="button" class="range-preset" data-days="${value}">${value}d</button>`),`<button type="button" class="range-preset active" data-days="${maxChartDays}">All</button>`].join("");

  function trailingSeries(series, days) {
    if (!series.length || days >= maxChartDays) return series;
    const end=new Date(`${series[series.length-1].date}T00:00:00Z`);
    const cutoff=new Date(end);
    cutoff.setUTCDate(cutoff.getUTCDate()-days+1);
    const filtered=series.filter(point=>new Date(`${point.date}T00:00:00Z`)>=cutoff);
    return filtered.length ? filtered : series.slice(-1);
  }
  function renderCharts(days) {
    const visibleActive=trailingSeries(activeSeries,days);
    const allByDate=new Map(allSeries.map(point=>[point.date,point]));
    const adoptionPoints=visibleActive.map(point=>({
      date:point.date,
      activeAdoption:point.adoption,
      allAdoption:allByDate.get(point.date)?.adoption || 0
    }));
    byId("adoption-chart").innerHTML=svgLineChart(adoptionPoints,[
      {key:"activeAdoption",color:"#166cc4",format:pct},
      {key:"allAdoption",color:"#6fad16",format:pct}
    ],{yMax:100,formatY:value=>`${Math.round(value)}%`,label:"Active-user and all-user passkey adoption over time"});
    byId("population-chart").innerHTML=svgLineChart(visibleActive,[
      {key:"registered",color:"#166cc4",format:shortNum},
      {key:"remaining",color:"#c67a00",format:shortNum}
    ],{
      yMax:Math.max(summary.activeUsers || 0,1),
      formatY:shortNum,
      label:"Registered and remaining active users over time"
    });
    byId("velocity-chart").innerHTML=svgBarChart(visibleActive,"newRegistrations","#166cc4","New active-user passkey registrations per reporting interval");
    byId("chart-days-output").textContent=days>=maxChartDays?`All ${maxChartDays} days`:`Last ${days} days`;
    document.querySelectorAll(".range-preset").forEach(button=>button.classList.toggle("active",Number(button.dataset.days)===days));
  }
  chartRange.addEventListener("input",event=>renderCharts(Number(event.target.value)));
  byId("range-presets").addEventListener("click",event=>{
    const button=event.target.closest(".range-preset");
    if(!button)return;
    chartRange.value=button.dataset.days;
    renderCharts(Number(button.dataset.days));
  });
  renderCharts(maxChartDays);

  const targetPct=summary.targetPercent || 90;
  const targetProgress=Math.min(100,targetPct?100*Number(summary.activeAdoption||0)/targetPct:0);
  byId("target-insight").innerHTML=`<div class="insight-value">${summary.usersToTarget?num(summary.usersToTarget):"Reached"}</div><p>${summary.usersToTarget?`additional active users are needed to reach ${targetPct}%.`:`The ${targetPct}% active-user target has been achieved.`}</p><div class="progress-track" aria-label="${pct(targetProgress)} of target achieved"><div class="progress-fill" style="width:${targetProgress}%"></div></div><p>${pct(summary.activeAdoption)} current adoption</p>`;
  byId("pace-insight").innerHTML=summary.weeklyRegistrationVelocity>0
    ?`<div class="insight-value">${num(summary.weeklyRegistrationVelocity)}/week</div><p>Average active-user registration pace across the last 30 days.</p><p>${summary.estimatedWeeksToTarget===0?"Target already reached.":`At this pace, approximately ${num(summary.estimatedWeeksToTarget)} weeks to target.`}</p>`
    :`<div class="insight-value">No recent pace</div><p>No active-user registrations were recorded in the last 30 days among methods that still exist.</p>`;
  const topSmsApps=(data.applications||[]).filter(a=>Number(a.smsUsers||0)>0).sort((a,b)=>Number(b.smsUsers)-Number(a.smsUsers)).slice(0,2);
  const passwordPolicies=(data.riskPolicies||[]).filter(p=>p.passwordChange);
  byId("blocker-insight").innerHTML=topSmsApps.length
    ?`<div class="insight-value">${num(topSmsApps[0].smsUsers)}</div><p>users received SMS in the leading application: <strong>${esc(topSmsApps[0].appDisplayName)}</strong>.</p>${passwordPolicies.length?`<p>${num(passwordPolicies.length)} password-change risk ${passwordPolicies.length===1?"policy":"policies"} also require review.</p>`:""}`
    :`<div class="insight-value">${passwordPolicies.length?num(passwordPolicies.length):"None"}</div><p>${passwordPolicies.length?"password-change risk policies require passwordless readiness review.":"No major blocker signal was found in the collected datasets."}</p>`;

  byId("experience-kpis").innerHTML=summary.signInExperienceAvailable
    ?[
      summary.signInDurationSamples>0
        ?summary.signInDurationStatistic==="average"
          ?experienceKpi(duration(summary.medianSignInDurationMs),"Average Microsoft Entra processing time",`Average across ${num(summary.signInDurationSamples)} successful events with timing data.`,"primary")
          :experienceKpi(duration(summary.medianSignInDurationMs),"Typical Microsoft Entra processing time",`Half completed within this time; 95% completed within ${duration(summary.p95SignInDurationMs)}.`,"primary")
        :experienceKpi("No timing data","Microsoft Entra processing time","This workspace returned zero for DurationMs, so a meaningful processing time cannot be calculated.",""),
      experienceKpi(pct(summary.failedInteractiveRate),"Interactive sign-in attempts that failed",`${num(summary.failedInteractiveSignIns)} of ${num(summary.interactiveSignInEvents)} attempts failed; ${num(summary.usersWithFailedInteractiveSignIns)} distinct users were affected.`,summary.failedInteractiveSignIns?"risk":"good"),
      experienceKpi(num(summary.usersWithCaNotAppliedSignIns),"Users with successful sign-ins where no Conditional Access policy applied",`${num(summary.caNotAppliedSuccessfulSignIns)} sign-ins (${pct(summary.caNotAppliedRate)} of successful attempts). No policy matched both that user and application.`,summary.caNotAppliedSuccessfulSignIns?"warn":"good"),
      experienceKpi(num(summary.usersWithNoMfaEvidenceSignIns),"Users with successful sign-ins that showed no MFA evidence",`${num(summary.noMfaEvidenceSuccessfulSignIns)} sign-ins (${pct(summary.noMfaEvidenceRate)}). Logs showed no MFA requirement, method, or accepted MFA claim.`,summary.noMfaEvidenceSuccessfulSignIns?"warn":"good")
    ].join("")
    :'<p class="empty">This snapshot does not contain the sign-in telemetry needed for timing, failure, Conditional Access, or MFA measurements. Run the current analyzer version again to collect it.</p>';

  const cohorts=rootData.cohorts||[];
  byId("cohort-progress").innerHTML=cohorts.length
    ?`<div class="cohort-progress">${cohorts.map(row=>`<div class="cohort-row"><div class="cohort-label"><strong>${esc(row.cohort)}</strong><span>${num(row.withPasskey)} of ${num(row.activeUsers)} active users</span></div><div class="stacked" aria-label="${pct(row.adoption)} registered"><span class="registered" style="width:${Math.min(100,row.adoption)}%"></span><span class="remaining" style="width:${Math.max(0,100-row.adoption)}%"></span></div><div class="cohort-value">${pct(row.adoption)}</div></div>`).join("")}</div>`
    :'<div class="empty"><p><strong>No workforce groups were configured.</strong> A workforce group is an Entra user group you want to compare, such as a department, location, or rollout wave.</p><p>Copy <code>samples/cohorts.json</code>, replace its sample IDs with your Entra user-group object IDs, then rerun with <code>-CohortMapPath ./cohorts.json</code>.</p></div>';

  byId("activity-table").innerHTML=table(
    ["Population","Users","With passkey","Remaining","Adoption"],
    [
      ["Active (10+ successful sign-ins)",num(summary.activeUsers),num(summary.activeWithPasskey),num(Math.max(0,summary.activeUsers-summary.activeWithPasskey)),`<strong class="good-text">${pct(summary.activeAdoption)}</strong>`],
      ["Occasional (1-9 successful sign-ins)",num(summary.occasionalUsers),num(summary.occasionalWithPasskey),num(Math.max(0,summary.occasionalUsers-summary.occasionalWithPasskey)),pct(summary.occasionalAdoption)],
      ["All measured (1+ successful sign-in)",num(summary.allUsers),num(summary.allWithPasskey),num(Math.max(0,summary.allUsers-summary.allWithPasskey)),`<strong>${pct(summary.allAdoption)}</strong>`]
    ],["","num","num","num","num"]
  );
  byId("cohort-table").innerHTML=table(
    ["Population","Active users","With passkey","Remaining","Adoption"],
    cohorts.map(x=>[esc(x.cohort),num(x.activeUsers),num(x.withPasskey),num(Math.max(0,x.activeUsers-x.withPasskey)),pct(x.adoption)]),
    ["","num","num","num","num"]
  );
  byId("registration-table").innerHTML=table(
    ["Week","Activity","Result","Events","Successful"],
    (data.registrationEvents||[]).map(x=>[esc(new Date(x.Week).toLocaleDateString()),esc(x.ActivityDisplayName),esc(x.Result),num(x.Events),num(x.Successful)]),
    ["","","","num","num"]
  );

  function renderApps(filter) {
    const needle=String(filter||"").toLowerCase();
    const rows=(data.applications||[]).filter(app=>`${app.appDisplayName} ${app.appId}`.toLowerCase().includes(needle));
    byId("apps-table").innerHTML=table(
      ["Application","Users","Sessions","Passkey sessions","SMS sessions","Users receiving SMS","Passkey share"],
      rows.map(app=>[
        `<strong>${esc(app.appDisplayName||"Unnamed app")}</strong><br><span class="muted">${esc(app.appId)}</span>`,
        num(app.users),num(app.sessions),num(app.passkeySessions),num(app.smsSessions),
        `<strong class="${app.smsUsers?"warn-text":"good-text"}">${num(app.smsUsers)}</strong>`,pct(app.passkeyShare)
      ]),["","num","num","num","num","num","num"]
    );
  }
  renderApps("");
  byId("app-search").addEventListener("input",event=>renderApps(event.target.value));

  byId("failure-kpis").innerHTML=(data.failureCodes||[]).map(item=>
    kpi(num(item.events),`${item.code} events across ${num(item.users)} users`,item.events?"risk":"good")
  ).join("");
  byId("policy-table").innerHTML=table(
    ["Policy","State","User risk","Controls"],
    (data.riskPolicies||[]).map(x=>[esc(x.displayName),esc(x.state),esc(x.userRiskLevels),esc(x.controls)])
  );
  byId("risk-table").innerHTML=table(
    ["Risk level","State","Detail","Users","Events"],
    (data.riskSummary||[]).map(x=>[esc(x.RiskLevel),esc(x.RiskState),esc(x.RiskDetail),num(x.Users),num(x.Events)]),
    ["","","","num","num"]
  );
  byId("failure-table").innerHTML=table(
    ["Code","Description","Application","Users","Events","First seen","Last seen"],
    (data.failures||[]).slice(0,100).map(x=>[esc(x.ResultType),esc(x.ResultDescription),esc(x.AppDisplayName),num(x.Users),num(x.Events),esc(x.FirstSeen),esc(x.LastSeen)]),
    ["","","","num","num","",""]
  );
  byId("limitations").innerHTML=`<ul>${(data.limitations||[]).map(item=>`<li>${esc(item)}</li>`).join("")}</ul>`;

  const initial=location.hash.slice(1);
  if(initial&&byId(initial))document.querySelector(`.tab[data-tab="${CSS.escape(initial)}"]`)?.click();
})();

