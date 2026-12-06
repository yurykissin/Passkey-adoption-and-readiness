(function renderPopulation(context, requestedGroup) {
  "use strict";
  const previousDays = context.mounted ? Number(document.getElementById("chart-days").value) : null;
  const previousPeriod = context.signInPeriod;
  context.cleanup?.();
  document.getElementById("main").innerHTML=context.template;
  const lifecycle = new AbortController();
  let chartObserver;
  context.cleanup=() => {
    lifecycle.abort();
    chartObserver?.disconnect();
  };
  context.mounted=true;
  function listen(target, type, handler) {
    target.addEventListener(type,handler,{signal:lifecycle.signal});
  }
  const rootData = context.data;
  const workforceGroups = rootData.workforceGroups || [];
  const selectedGroup = workforceGroups.find(group => group.id === requestedGroup);
  const data = selectedGroup?.analysis || rootData;
  const scopeLabel = selectedGroup?.displayName || "Entire organization";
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
  byId("population-label").textContent=`Report population: ${scopeLabel}`;

  if (workforceGroups.length) {
    const picker=byId("scope-picker");
    const select=byId("workforce-scope");
    picker.hidden=false;
    select.innerHTML=`<option value="">Entire organization</option>${workforceGroups.map(group=>
      `<option value="${esc(group.id)}"${group.id===requestedGroup?" selected":""}>${esc(group.displayName)} (${num(group.memberCount)})</option>`
    ).join("")}`;
    listen(select,"change",event=>{
      const url=new URL(location.href);
      if(event.target.value)url.searchParams.set("group",event.target.value);
      else url.searchParams.delete("group");
      history.replaceState(null,"",url.href);
      renderPopulation(context,event.target.value);
      document.getElementById("workforce-scope").focus({preventScroll:true});
    });
  }

  const tabs = Array.from(document.querySelectorAll(".tab"));
  tabs.forEach((button, index) => {
    listen(button,"click", () => {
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
    listen(button,"keydown", event => {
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

  const sortCell = (value, html) => ({value, html:html ?? esc(value)});
  const countCell = value => sortCell(Number(value || 0), num(value));
  const percentCell = value => sortCell(Number(value || 0), pct(value));
  const dateCell = (value, html) => sortCell(Date.parse(value) || 0, html ?? esc(value));
  const tableSorts = new Map();
  const collator = new Intl.Collator(undefined, {numeric:true, sensitivity:"base"});

  function sortTable(element, state) {
    const rows = Array.from(element.tBodies[0].rows);
    rows.sort((a,b) => {
      const left = a.cells[state.column], right = b.cells[state.column];
      const comparison = left.dataset.sortType === "number"
        ? Number(left.dataset.sortValue) - Number(right.dataset.sortValue)
        : collator.compare(left.textContent.trim(), right.textContent.trim());
      return state.direction === "ascending" ? comparison : -comparison;
    });
    element.tBodies[0].append(...rows);
    Array.from(element.tHead.rows[0].cells).forEach((header,index) => {
      const direction = index === state.column ? state.direction : "none";
      header.setAttribute("aria-sort",direction);
      header.querySelector(".sort-indicator").innerHTML=direction === "none" ? "&#8597;" : direction === "ascending" ? "&#8593;" : "&#8595;";
    });
  }

  function renderTable(id, headers, rows, classes, emptyMessage) {
    const container = byId(id);
    if (!rows.length) {
      container.innerHTML=`<p class="empty" role="status">${esc(emptyMessage || "No evidence was collected for this section.")}</p>`;
      return;
    }
    container.innerHTML=`<div class="table-wrap"><table><thead><tr>${headers.map(h =>
      `<th scope="col" aria-sort="none"><button type="button" class="table-sort">${esc(h)}<span class="sort-indicator" aria-hidden="true">&#8597;</span></button></th>`
    ).join("")}</tr></thead><tbody>${rows.map(row => `<tr>${row.map((cell,i) => {
      const typed = typeof cell === "object";
      const attributes = typed ? ` data-sort-value="${esc(cell.value)}" data-sort-type="${typeof cell.value === "number" ? "number" : "text"}"` : "";
      return `<td class="${classes?.[i] || ""}"${attributes}>${typed ? cell.html : cell}</td>`;
    }).join("")}</tr>`).join("")}</tbody></table></div>`;
    if (tableSorts.has(id)) sortTable(container.querySelector("table"), tableSorts.get(id));
  }

  listen(document,"click",event => {
    const button = event.target.closest(".table-sort");
    if (!button) return;
    const header = button.closest("th");
    const element = button.closest("table");
    const id = element.closest(".table-wrap").parentElement.id;
    const state = {
      column:header.cellIndex,
      direction:header.getAttribute("aria-sort") === "ascending" ? "descending" : "ascending"
    };
    tableSorts.set(id,state);
    sortTable(element,state);
  });

  const chartStates = context.chartStates;
  const chartColors = ["#166cc4","#6fad16","#c67a00","#8053b8","#00877a","#b4232a","#ba4f8d","#354e76"];
  function chartState(id, entries, render) {
    if (!chartStates.has(id)) chartStates.set(id,{hidden:new Set(),colors:new Map()});
    const state = chartStates.get(id);
    state.entries = entries;
    state.render = render;
    entries.forEach(entry => {
      if (!state.colors.has(entry.key)) {
        const index = state.colors.size;
        state.colors.set(entry.key,entry.color || chartColors[index] || `hsl(${(index * 137.5) % 360} 55% 40%)`);
      }
    });
    return state;
  }
  function chartChoices(id, entries, label, options = {}) {
    const state = chartStates.get(id);
    const selected = entries.filter(entry => !state.hidden.has(entry.key)).length;
    const open = byId(`${id}-choices`)?.closest("details")?.open;
    const choices = `<fieldset id="${id}-choices" class="chart-selector">
      <legend>${esc(label)}</legend>
      <div class="chart-selection-actions">
        <button type="button" data-chart="${id}" data-chart-action="all">Select all</button>
        <button type="button" data-chart="${id}" data-chart-action="none">Clear all</button>
      </div>
      <div class="chart-choice-list${options.counts?" method-legend":""}">${entries.map(entry => {
        const checked = !state.hidden.has(entry.key);
        const share = checked && options.total ? Number(entry.value) / options.total * 100 : 0;
        return `<label class="chart-choice${checked?"":" excluded"}">
          <input type="checkbox" data-chart="${id}" data-chart-item="${esc(entry.key)}"${checked?" checked":""}>
          <span class="method-swatch" style="background:${state.colors.get(entry.key)}" aria-hidden="true"></span>
          <span class="chart-choice-label">${esc(entry.label)}</span>${options.counts
            ? `<strong class="method-count">${num(entry.value)} (${checked?pct(share):"hidden"})</strong>` : ""}
        </label>`;
      }).join("")}</div>
    </fieldset>`;
    return options.collapsed
      ? `<details class="chart-filter"${open?" open":""}><summary>${esc(label)} (${selected}/${entries.length})</summary>${choices}</details>`
      : choices;
  }
  function selectedChartEntries(id, entries) {
    return entries.filter(entry => !chartStates.get(id).hidden.has(entry.key));
  }
  listen(document,"change",event => {
    const input = event.target.closest("input[data-chart-item]");
    if (!input) return;
    const {chart,chartItem} = input.dataset;
    const state = chartStates.get(chart);
    if (input.checked) state.hidden.delete(chartItem);
    else state.hidden.add(chartItem);
    state.render();
    Array.from(byId(`${chart}-choices`).querySelectorAll("input")).find(item => item.dataset.chartItem === chartItem)?.focus({preventScroll:true});
  });
  listen(document,"click",event => {
    const button = event.target.closest("button[data-chart-action]");
    if (!button) return;
    const {chart,chartAction} = button.dataset;
    const state = chartStates.get(chart);
    state.entries.forEach(entry => {
      if (chartAction === "all") state.hidden.delete(entry.key);
      else state.hidden.add(entry.key);
    });
    state.render();
    byId(`${chart}-choices`).querySelector(`[data-chart-action="${chartAction}"]`).focus({preventScroll:true});
  });

  function pieChart(id, label, entries, caption) {
    const state = chartStates.get(id);
    const selected = selectedChartEntries(id,entries).filter(entry => entry.value > 0);
    const total = selected.reduce((sum,entry) => sum + Number(entry.value),0);
    const fullTotal = entries.reduce((sum,entry) => sum + Number(entry.value),0);
    let angle = -Math.PI / 2;
    const slices = selected.map(entry => {
      const color = state.colors.get(entry.key);
      const share = Number(entry.value) / total * 100;
      const end = angle + share / 100 * Math.PI * 2;
      const title = `${entry.label}: ${num(entry.value)} (${pct(share)})`;
      const shape = selected.length === 1
        ? `<circle cx="160" cy="160" r="145" fill="${color}"><title>${esc(title)}</title></circle>`
        : `<path d="M160,160 L${160+145*Math.cos(angle)},${160+145*Math.sin(angle)} A145,145 0 ${share>50?1:0},1 ${160+145*Math.cos(end)},${160+145*Math.sin(end)} Z" fill="${color}" stroke="#fff" stroke-width="2"><title>${esc(title)}</title></path>`;
      angle = end;
      return {shape,label:entry.label,color,share,value:entry.value};
    });
    return `<div class="auth-methods">
      ${total ? `<svg viewBox="0 0 320 320" role="img" aria-labelledby="${id}-title ${id}-description">
        <title id="${id}-title">${esc(label)}</title>
        <desc id="${id}-description">${esc(slices.map(slice => `${slice.label}: ${num(slice.value)} (${pct(slice.share)})`).join("; "))}</desc>
        ${slices.map(slice => slice.shape).join("")}
      </svg>` : '<p class="empty" role="status">No selected methods have data in this period. Select a method to show the chart.</p>'}
      <div>${chartChoices(id,entries,"Show methods",{counts:true,total})}<p class="auth-methods-total" role="status">${esc(caption(total,fullTotal))} Percentages use selected methods only.</p></div>
    </div>`;
  }
  function renderAuthMethods() {
    const inventory = data.configuredAuthMethods;
    if (!inventory?.reportedUsers) {
      byId("auth-methods-chart").innerHTML=`<p class="empty">${esc(scopeLabel)}: ${summary.enabledUsers === 0
        ? "No enabled accounts are in this population."
        : "No authentication-method registration details are available for this population in this snapshot. Organization-wide registrations are not substituted."}</p>`;
      return;
    }
    const methods = (inventory.methods || []).filter(method => method.users > 0);
    if (!methods.length) {
      byId("auth-methods-chart").innerHTML=`<p class="empty">${esc(scopeLabel)}: No configured authentication methods were reported for ${num(inventory.reportedUsers)} enabled accounts.</p>`;
      return;
    }
    const names = {
      mobilePhone:"Mobile phone", alternateMobilePhone:"Alternate mobile phone", officePhone:"Office phone",
      microsoftAuthenticatorPush:"Microsoft Authenticator (push)", softwareOneTimePasscode:"Software OATH",
      hardwareOneTimePasscode:"Hardware OATH", microsoftAuthenticatorPasswordless:"Microsoft Authenticator (passwordless)",
      windowsHelloForBusiness:"Windows Hello for Business", fido2SecurityKey:"FIDO2 security key",
      passKeyDeviceBound:"Device-bound passkey", passKeyDeviceBoundAuthenticator:"Passkey in Microsoft Authenticator",
      passKeySynced:"Synced passkey", temporaryAccessPass:"Temporary Access Pass",
      email:"Email", securityQuestion:"Security questions"
    };
    const entries = methods.map(method => ({key:method.method,label:names[method.method] || method.method,value:method.users}));
    chartState("auth-methods",entries,renderAuthMethods);
    byId("auth-methods-chart").innerHTML=pieChart("auth-methods","Configured authentication methods",
      entries,
      (shown,total) => `${scopeLabel}: ${num(shown)} of ${num(total)} user-method registrations shown; registration-report coverage: ${num(inventory.reportedUsers)} of ${num(summary.enabledUsers)} enabled accounts.`
    );
  }
  renderAuthMethods();

  const signInPeriods = data.signInMethods?.periods || [];
  const signInMethodNames = Array.from(new Set(signInPeriods.flatMap(period => period.methods.map(method => method.method))));
  function renderSignInMethods(days) {
    const period = signInPeriods.find(item => item.days === days);
    byId("signin-method-periods").innerHTML=[30,60,90].map(value => {
      const available = signInPeriods.some(item => item.days === value && item.available);
      return `<button type="button" class="range-preset${value===days?" active":""}" data-period="${value}" aria-pressed="${value===days}"${available?"":" disabled"}>${value} days</button>`;
    }).join("");
    const container = byId("signin-methods-chart");
    if (!data.signInMethods?.available) {
      container.innerHTML=`<p class="empty">${esc(scopeLabel)}: No authentication-method usage evidence is available for this population in this snapshot. Organization-wide totals and configured registrations are not substituted. A new Log Analytics collection is needed if this snapshot predates method-usage collection.</p>`;
    } else if (!period?.available) {
      container.innerHTML=`<p class="empty">${esc(scopeLabel)}: Only ${num(data.signInMethods.windowDays)} days were requested at collection. Collect at least 30 days to display a full reporting period.</p>`;
    } else if (!period.signIns) {
      container.innerHTML=`<p class="empty">${esc(scopeLabel)}: No successful interactive sign-in events were recorded in the last ${days} days within the collected evidence.</p>`;
    } else {
      const counts = new Map(period.methods.map(method => [method.method,method.signIns]));
      const entries = signInMethodNames.map(method => ({key:method,label:method,value:counts.get(method) || 0}));
      chartState("signin-methods",entries,() => renderSignInMethods(days));
      container.innerHTML=pieChart("signin-methods",`Authentication methods used in the last ${days} days`,
        entries,
        (shown,total) => `${scopeLabel}: ${num(shown)} of ${num(total)} successful interactive sign-in log events shown in the last ${days} days.`
      );
    }
  }
  renderSignInMethods(signInPeriods.find(period => period.days === previousPeriod && period.available)?.days ||
    signInPeriods.find(period => period.available)?.days || 30);
  listen(byId("signin-method-periods"),"click",event => {
    const button = event.target.closest("button[data-period]");
    if (button && !button.disabled) {
      context.signInPeriod=Number(button.dataset.period);
      renderSignInMethods(context.signInPeriod);
      byId("signin-method-periods").querySelector(`[data-period="${button.dataset.period}"]`).focus({preventScroll:true});
    }
  });

  function svgLineChart(points, definitions, options) {
    if (!points.length) return '<p class="empty">No timeline evidence is available.</p>';
    if (!definitions.length) return '<p class="empty" role="status">No series selected. Select a series to show the chart.</p>';
    const width=options.width || 920,height=350,left=58,right=54,top=28,bottom=52;
    const innerW=width-left-right,innerH=height-top-bottom;
    const yMax=Math.max(options.yMax || 0,1);
    const x=i=>left+(points.length===1?innerW/2:i*innerW/(points.length-1));
    const y=v=>top+innerH-(Math.max(0,Math.min(yMax,Number(v||0)))/yMax)*innerH;
    const tickCount=5;
    const grid=Array.from({length:tickCount+1},(_,i)=>{
      const value=yMax*i/tickCount, yy=y(value);
      return `<line x1="${left}" y1="${yy}" x2="${width-right}" y2="${yy}" stroke="#d7e1ed" stroke-width="1"/><text x="${left-10}" y="${yy+4}" text-anchor="end" fill="#60708c" font-size="12">${esc(options.formatY(value))}</text>`;
    }).join("");
    const labelEvery=Math.max(1,Math.ceil(points.length/Math.max(2,Math.floor(innerW/110))));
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

  function svgBarChart(points, key, color, label, chartWidth, includedDates) {
    if (!points.length) return '<p class="empty">No registration velocity evidence is available.</p>';
    const selected = points.filter(point => includedDates.has(point.date));
    if (!selected.length) return '<p class="empty" role="status">No intervals selected. Select an interval to show the chart.</p>';
    const width=chartWidth || 760,height=290,left=50,right=24,top=22,bottom=48;
    const innerW=width-left-right,innerH=height-top-bottom;
    const max=Math.max(...selected.map(p=>Number(p[key]||0)),1);
    const gap=3,barW=Math.max(2,innerW/points.length-gap);
    const labelEvery=Math.max(1,Math.ceil(points.length/Math.max(2,Math.floor(innerW/110))));
    const grid=[0,.25,.5,.75,1].map(r=>{
      const yy=top+innerH-innerH*r;
      return `<line x1="${left}" y1="${yy}" x2="${width-right}" y2="${yy}" stroke="#d7e1ed"/><text x="${left-8}" y="${yy+4}" text-anchor="end" fill="#60708c" font-size="11">${shortNum(max*r)}</text>`;
    }).join("");
    const bars=points.map((p,i)=>{
      if (!includedDates.has(p.date)) return "";
      const value=Number(p[key]||0),h=value/max*innerH,x=left+i*innerW/points.length,y=top+innerH-h;
      const xlabel=(i%labelEvery===0||i===points.length-1)?`<text x="${x+barW/2}" y="${height-17}" text-anchor="middle" fill="#60708c" font-size="11">${esc(dateLabel(p.date))}</text>`:"";
      return `<rect x="${x}" y="${y}" width="${barW}" height="${Math.max(1,h)}" rx="3" fill="${color}"><title>${esc(dateLabel(p.date))}: ${num(value)}</title></rect>${xlabel}`;
    }).join("");
    return `<svg viewBox="0 0 ${width} ${height}" role="img" aria-label="${esc(label)}">${grid}${bars}</svg>`;
  }

  const activeSeries=executive.activeSeries || [];
  const allSeries=executive.allSeries || [];
  const adoptionDefinitions = [
    {key:"activeAdoption",label:"Active users",color:"#166cc4",format:pct},
    {key:"allAdoption",label:"All measured users",color:"#6fad16",format:pct}
  ];
  const populationDefinitions = [
    {key:"registered",label:"Registered",color:"#166cc4",format:shortNum},
    {key:"remaining",label:"Remaining",color:"#c67a00",format:shortNum}
  ];
  const maxChartDays=Math.max(1,Number(summary.windowDays || 1));
  const minChartDays=Math.min(maxChartDays,Math.max(7,Number(executive.grainDays || 1)));
  const chartRange=byId("chart-days");
  chartRange.min=String(minChartDays);
  chartRange.max=String(maxChartDays);
  chartRange.step="1";
  chartRange.value=String(previousDays ? Math.min(maxChartDays,Math.max(minChartDays,previousDays)) : maxChartDays);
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
    const redraw = () => renderCharts(Number(chartRange.value));
    chartState("adoption",adoptionDefinitions,redraw);
    chartState("population",populationDefinitions,redraw);
    chartState("velocity",activeSeries.map(point => ({key:point.date,label:dateLabel(point.date),color:"#166cc4"})),redraw);
    byId("adoption-filter").innerHTML=chartChoices("adoption",adoptionDefinitions,"Show series");
    byId("population-filter").innerHTML=chartChoices("population",populationDefinitions,"Show series");
    byId("velocity-filter").innerHTML=chartChoices("velocity",visibleActive.map(point => ({key:point.date,label:dateLabel(point.date)})),"Select intervals",{collapsed:true});
    byId("adoption-chart").innerHTML=svgLineChart(adoptionPoints,selectedChartEntries("adoption",adoptionDefinitions),
      {width:byId("adoption-chart").clientWidth,yMax:100,formatY:value=>`${Math.round(value)}%`,label:"Selected passkey adoption series over time"});
    byId("population-chart").innerHTML=svgLineChart(visibleActive,selectedChartEntries("population",populationDefinitions),{
      width:byId("population-chart").clientWidth,
      yMax:Math.max(summary.activeUsers || 0,1),
      formatY:shortNum,
      label:"Selected active-user population series over time"
    });
    byId("velocity-chart").innerHTML=svgBarChart(visibleActive,"newRegistrations","#166cc4","New active-user passkey registrations for selected intervals",byId("velocity-chart").clientWidth,
      new Set(selectedChartEntries("velocity",visibleActive.map(point => ({key:point.date}))).map(point => point.key)));
    byId("chart-days-output").textContent=days>=maxChartDays?`All ${maxChartDays} days`:`Last ${days} days`;
    byId("range-presets").querySelectorAll(".range-preset").forEach(button=>button.classList.toggle("active",Number(button.dataset.days)===days));
  }
  listen(chartRange,"input",event=>renderCharts(Number(event.target.value)));
  listen(byId("range-presets"),"click",event=>{
    const button=event.target.closest(".range-preset");
    if(!button)return;
    chartRange.value=button.dataset.days;
    renderCharts(Number(button.dataset.days));
  });
  renderCharts(Number(chartRange.value));
  let chartWidths = "";
  chartObserver = new ResizeObserver(() => {
    const widths = ["adoption-chart","population-chart","velocity-chart"].map(id => byId(id).clientWidth);
    const signature = widths.join(",");
    if (!widths[0] || signature === chartWidths) return;
    chartWidths = signature;
    renderCharts(Number(chartRange.value));
  });
  ["adoption-chart","population-chart","velocity-chart"].forEach(id => chartObserver.observe(byId(id)));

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
  function renderCohortProgress() {
    if (!cohorts.length) {
      byId("cohort-progress").innerHTML='<div class="empty"><p><strong>No workforce groups were configured.</strong> A workforce group is an Entra user group you want to compare, such as a department, location, or rollout wave.</p><p>Copy <code>samples/cohorts.json</code>, replace its sample IDs with your Entra user-group object IDs, then rerun with <code>-CohortMapPath ./cohorts.json</code>.</p></div>';
      return;
    }
    const entries = cohorts.map(row => ({key:row.cohort,label:row.cohort,color:"#166cc4",row}));
    chartState("cohorts",entries,renderCohortProgress);
    const selected = selectedChartEntries("cohorts",entries);
    byId("cohort-progress").innerHTML=chartChoices("cohorts",entries,"Select workforce groups",{collapsed:true})+
      (selected.length
        ? `<div class="cohort-progress">${selected.map(({row})=>`<div class="cohort-row"><div class="cohort-label"><strong>${esc(row.cohort)}</strong><span>${num(row.withPasskey)} of ${num(row.activeUsers)} active users</span></div><div class="stacked" aria-label="${pct(row.adoption)} registered"><span class="registered" style="width:${Math.min(100,row.adoption)}%"></span><span class="remaining" style="width:${Math.max(0,100-row.adoption)}%"></span></div><div class="cohort-value">${pct(row.adoption)}</div></div>`).join("")}</div>`
        : '<p class="empty" role="status">No workforce groups selected. Select a group to show the chart.</p>');
  }
  renderCohortProgress();

  const activityRows = [
    ["Active (10+ successful sign-ins)",summary.activeUsers,summary.activeWithPasskey,sortCell(Number(summary.activeAdoption||0),`<strong class="good-text">${pct(summary.activeAdoption)}</strong>`)],
    ["Occasional (1-9 successful sign-ins)",summary.occasionalUsers,summary.occasionalWithPasskey,percentCell(summary.occasionalAdoption)],
    ["All measured (1+ successful sign-in)",summary.allUsers,summary.allWithPasskey,sortCell(Number(summary.allAdoption||0),`<strong>${pct(summary.allAdoption)}</strong>`)]
  ];
  function renderActivity(filter) {
    const needle = String(filter || "").trim().toLowerCase();
    renderTable("activity-table",
      ["Population","Users","With passkey","Remaining","Adoption"],
      activityRows.filter(row => row[0].toLowerCase().includes(needle)).map(row => [
        esc(row[0]),countCell(row[1]),countCell(row[2]),countCell(Math.max(0,row[1]-row[2])),row[3]
      ]),["","num","num","num","num"],needle ? "No activity groups match your search." : undefined
    );
  }
  function renderCohorts(filter) {
    const needle = String(filter || "").trim().toLowerCase();
    renderTable("cohort-table",
      ["Population","Active users","With passkey","Remaining","Adoption"],
      cohorts.filter(row => String(row.cohort).toLowerCase().includes(needle)).map(x=>[
        esc(x.cohort),countCell(x.activeUsers),countCell(x.withPasskey),countCell(Math.max(0,x.activeUsers-x.withPasskey)),percentCell(x.adoption)
      ]),["","num","num","num","num"],needle ? "No workforce groups match your search." : undefined
    );
  }
  renderActivity("");
  renderCohorts("");
  listen(byId("activity-search"),"input",event=>renderActivity(event.target.value));
  listen(byId("cohort-search"),"input",event=>renderCohorts(event.target.value));
  renderTable("registration-table",
    ["Week","Activity","Result","Events","Successful"],
    (data.registrationEvents||[]).map(x=>[dateCell(x.Week,esc(new Date(x.Week).toLocaleDateString())),esc(x.ActivityDisplayName),esc(x.Result),countCell(x.Events),countCell(x.Successful)]),
    ["","","","num","num"]
  );

  function renderApps(filter) {
    const needle=String(filter||"").trim().toLowerCase();
    const applications=data.applications||[];
    const smsOnly=byId("app-sms-only").checked;
    const smsApps=applications.filter(app=>Number(app.smsSessions||0)>0 || Number(app.smsUsers||0)>0);
    const rows=(smsOnly?smsApps:applications).filter(app=>`${app.appDisplayName} ${app.appId}`.toLowerCase().includes(needle));
    byId("apps-summary").textContent=`${scopeLabel}: ${num(rows.length)} applications shown. ${num(smsApps.length)} of ${num(applications.length)} measured applications have recorded SMS activity.`;
    const emptyMessage=needle ? "No applications match your search and SMS filter."
      : smsOnly && applications.length ? "No SMS activity was recorded for the measured applications in this population. Clear the SMS filter to see all measured applications."
      : undefined;
    renderTable("apps-table",
      ["Application","Users","Sessions","Passkey sessions","SMS sessions","Users receiving SMS","Passkey share"],
      rows.map(app=>[
        `<strong>${esc(app.appDisplayName||"Unnamed app")}</strong><br><span class="muted">${esc(app.appId)}</span>`,
        countCell(app.users),countCell(app.sessions),countCell(app.passkeySessions),countCell(app.smsSessions),
        sortCell(Number(app.smsUsers||0),`<strong class="${app.smsUsers?"warn-text":"good-text"}">${num(app.smsUsers)}</strong>`),percentCell(app.passkeyShare)
      ]),["","num","num","num","num","num","num"],emptyMessage
    );
  }
  renderApps("");
  listen(byId("app-search"),"input",event=>renderApps(event.target.value));
  listen(byId("app-sms-only"),"change",()=>renderApps(byId("app-search").value));

  byId("failure-kpis").innerHTML=(data.failureCodes||[]).map(item=>
    kpi(num(item.events),`${item.code} events across ${num(item.users)} users`,item.events?"risk":"good")
  ).join("");
  renderTable("policy-table",
    ["Policy","State","User risk","Controls"],
    (data.riskPolicies||[]).map(x=>[esc(x.displayName),esc(x.state),esc(x.userRiskLevels),esc(x.controls)])
  );
  renderTable("risk-table",
    ["Risk level","State","Detail","Users","Events"],
    (data.riskSummary||[]).map(x=>[esc(x.RiskLevel),esc(x.RiskState),esc(x.RiskDetail),countCell(x.Users),countCell(x.Events)]),
    ["","","","num","num"]
  );
  renderTable("failure-table",
    ["Code","Description","Application","Users","Events","First seen","Last seen"],
    (data.failures||[]).slice(0,100).map(x=>[sortCell(Number(x.ResultType),esc(x.ResultType)),esc(x.ResultDescription),esc(x.AppDisplayName),countCell(x.Users),countCell(x.Events),dateCell(x.FirstSeen),dateCell(x.LastSeen)]),
    ["","","","num","num","",""]
  );
  byId("limitations").innerHTML=`<ul>${(data.limitations||[]).map(item=>`<li>${esc(item)}</li>`).join("")}</ul>`;

  const initial=location.hash.slice(1);
  if(initial&&byId(initial))document.querySelector(`.tab[data-tab="${CSS.escape(initial)}"]`)?.click();
})({
  data:JSON.parse(document.getElementById("report-data").textContent),
  template:document.getElementById("main").innerHTML,
  chartStates:new Map()
},new URLSearchParams(location.search).get("group"));

