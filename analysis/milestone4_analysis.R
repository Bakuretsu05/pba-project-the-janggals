# The Janggals: Milestone 4 (first analysis)
# Are Double 11 discounts real?
#
# Run this file from the analysis/ folder, so the data is at ../data/
# (same rule as analysis/README.md). milestone4_report.qmd runs this file,
# so every number in the report comes from here.
#
# What changed since Milestone 3: the price history now comes from BigGo
# (data/biggo.csv, 2026), which covers September to November, so we can
#   1. start each 30-day window on the day the Nov 11 price began,
#      not on Nov 11 itself (the instructor's feedback, point 2), and
#   2. add a second benchmark, the regular price in September and October,
#      which a short earlier sale such as Double 10 cannot pull down (point 1).

library(tidyverse)
library(infer)
library(broom)

# ---- 1. Load the data ----------------------------------------------------

scrapes <- read_csv("../data/scrapes.csv", show_col_types = FALSE)
biggo   <- read_csv("../data/biggo.csv", show_col_types = FALSE)
# changed_at is read as text: a change at exactly 00:00 would otherwise turn the
# whole column into dates. It is Taiwan time, parsed in section 5.
changes_2026 <- read_csv("../data/source/biggo_price_changes_2026.csv",
                         col_types = cols(changed_at = col_character()))
status_2026 <- read_csv("../biggo/records/collection_status_2026.csv",
                        show_col_types = FALSE)

event_day <- as.Date("2026-11-11")

# ---- 2. Benchmarks from the BigGo price history --------------------------

# For one year, one row per listing priced by BigGo on Nov 11:
#   nov11_price  BigGo's price at 15:07 on Nov 11 (the time our scrapers run)
#   start_day    the first day of the unbroken run of that price up to Nov 11
#   low_30       lowest 15:07 price in the 30 days before start_day (EU rule)
#   regular      median 15:07 price in September and October
#   first_day    the first day of the listing's BigGo record that year
# A price already charged on each of the 30 days before Nov 11 is a
# long-running price, not a Double 11 reduction: its window is the 30 days
# before Nov 11, so low_30 equals the Nov 11 price and its real discount is 0.
# A window with no BigGo prices in it gives NA, never a made-up minimum.
min_or_na <- function(x) if (length(x) == 0) NA_real_ else min(x)

price_benchmarks <- function(biggo, year) {
  day <- as.Date(paste0(year, "-11-11"))
  history <- biggo |>
    filter(format(date, "%Y") == year)

  nov11 <- history |>
    filter(date == day) |>
    select(platform, product_id, nov11_price = price)

  # Walk back from Nov 11 while the price stays the same on consecutive days
  runs <- history |>
    filter(date <= day) |>
    inner_join(nov11, by = c("platform", "product_id")) |>
    group_by(platform, product_id) |>
    arrange(desc(date), .by_group = TRUE) |>
    mutate(in_run = cumall(price == nov11_price &
                             date == day - (row_number() - 1))) |>
    summarize(run_start = min(date[in_run]),
              run_set_at = last(price_set_at[in_run]),  # BigGo time of the run's first day
              first_day = min(date),
              .groups = "drop") |>
    # the day that BigGo change first shows at 15:07 (readr labels the time UTC,
    # but the clock time is Taiwan's, so format() reads it correctly)
    mutate(set_day = as.Date(run_set_at) + (format(run_set_at, "%H:%M") > "15:07"))

  nov11 |>
    inner_join(runs, by = c("platform", "product_id")) |>
    mutate(
      # If the run reaches BigGo's first day for the listing, the price is older
      # than the record: use the day BigGo says it was set.
      start_day = if_else(run_start > first_day, run_start,
                          pmin(run_start, set_day)),
      standing = start_day <= day - 30,
      window_end = if_else(standing, day, start_day)
    ) |>
    left_join(select(history, platform, product_id, date, price),
              by = c("platform", "product_id")) |>
    group_by(platform, product_id, nov11_price, start_day, standing, first_day) |>
    summarize(
      low_30 = min_or_na(price[date >= window_end - 30 & date < window_end]),
      days_30 = sum(date >= window_end - 30 & date < window_end),
      low_30_fixed = min_or_na(price[date >= day - 30 & date < day]),  # Milestone 3's window
      regular = median(price[date >= as.Date(paste0(year, "-09-01")) &
                               date <= as.Date(paste0(year, "-10-31"))]),
      days_regular = sum(date >= as.Date(paste0(year, "-09-01")) &
                           date <= as.Date(paste0(year, "-10-31"))),
      .groups = "drop"
    )
}

bench_2026 <- price_benchmarks(biggo, "2026")

# Verify: one row per listing, and a standing price always has real discount 0
bench_2026 |> count(platform, product_id) |> filter(n > 1)   # 0 rows
bench_2026 |> filter(standing, low_30 != nov11_price)          # 0 rows
nrow(bench_2026)                                               # 269 listings
summary(bench_2026$days_30)

# ---- 3. The advertised discounts on Nov 11 --------------------------------

# One price per listing per day: the scheduled 15:07 run (data/README.md)
nov11_scrapes <- scrapes |>
  filter(slot == "15:07", date == event_day)

# Advertised: a crossed-out price above the sale price, as in Milestone 3
advertised_all <- nov11_scrapes |>
  filter(!is.na(original_price), sale_price < original_price)

# All three discounts use the same Nov 11 price (BigGo's, the lowest price on
# the page), so they differ only in the price they compare it with. Milestone 3
# measured the claim from the headline sale price, which on momo is often above
# a time-limited price shown on the same page.
listings <- advertised_all |>
  select(platform, product_id, category, sale_price, original_price,
         lowest_shown_price) |>
  inner_join(bench_2026, by = c("platform", "product_id")) |>
  mutate(
    claimed      = 1 - nov11_price / original_price,  # vs the crossed-out price
    real_low     = 1 - nov11_price / low_30,          # vs lowest price in 30 days before
    real_regular = 1 - nov11_price / regular,         # vs median Sep-Oct price
    overstated   = claimed - real_low,                # the part of the claim that is not real
    category = factor(category, levels = c("3C", "APPL", "BEAU", "FOOD", "HOME"))
  )

# Verify: 207 advertised listings, 194 of them with a BigGo price on Nov 11
nrow(advertised_all)
nrow(listings)
listings |> count(platform)
n_distinct(listings$product_id)
listings |> filter(if_any(c(claimed, real_low, real_regular), is.na))  # 0 rows
listings |> filter(claimed <= 0)                                     # 0 rows

# BigGo's Nov 11 price against our own scrape of the same page
sum(listings$nov11_price == listings$lowest_shown_price)

# ---- 4. Headline table: averages, shares and a regression ----------------

measures <- c("claimed", "real_low", "real_regular", "overstated")

to_long <- function(data) {
  data |>
    pivot_longer(all_of(measures), names_to = "measure", values_to = "value")
}

summarize_measures <- function(data) {
  data |>
    to_long() |>
    group_by(measure) |>
    summarize(average = mean(value), share = mean(value > 0), .groups = "drop")
}

regress_measures <- function(data) {
  data |>
    to_long() |>
    group_by(measure) |>
    group_modify(~ tidy(lm(value ~ platform + category, data = .x))) |>
    ungroup() |>
    select(measure, term, estimate)
}

obs_summary <- summarize_measures(listings)
obs_coefs   <- regress_measures(listings)
obs_r2 <- listings |>
  to_long() |>
  group_by(measure) |>
  summarize(r2 = summary(lm(value ~ platform + category))$r.squared)

obs_summary
obs_coefs

# Bootstrap (Week 13). We resample products, not listings: 66 products appear
# on both platforms, and their two prices are not independent draws.
set.seed(2026)
boot_products <- listings |>
  distinct(product_id) |>
  rep_slice_sample(prop = 1, replace = TRUE, reps = 1000)

boot_listings <- boot_products |>
  inner_join(listings, by = "product_id", relationship = "many-to-many")

boot_summary <- boot_listings |>
  group_by(replicate) |>
  group_modify(~ summarize_measures(.x)) |>
  ungroup()

boot_coefs <- boot_listings |>
  group_by(replicate) |>
  group_modify(~ regress_measures(.x)) |>
  ungroup()

# 95% percentile intervals: the middle 95% of the 1,000 bootstrap estimates
ci_summary <- boot_summary |>
  pivot_longer(c(average, share), names_to = "stat", values_to = "value") |>
  group_by(measure, stat) |>
  summarize(lower = quantile(value, 0.025), upper = quantile(value, 0.975),
            .groups = "drop")

ci_coefs <- boot_coefs |>
  group_by(measure, term) |>
  summarize(lower = quantile(estimate, 0.025), upper = quantile(estimate, 0.975),
            .groups = "drop")

# Verify: 1,000 replicates, every coefficient estimated in each of them
n_distinct(boot_summary$replicate)
boot_coefs |> count(measure, term) |> filter(n != 1000)  # 0 rows

# ---- 5. Checks on the headline numbers ------------------------------------

share_real <- function(x) mean(x > 0)

checks <- list()

# (a) Milestone 3's window: the 30 days before Nov 11, whatever the start day
checks$fixed_window <- listings |>
  summarize(average = mean(1 - nov11_price / low_30_fixed),
            share = share_real(1 - nov11_price / low_30_fixed))

# (b) The lowest price at any time of day, from BigGo's change points, not only
#     the 15:07 price (the EU rule counts every price charged). The window is
#     the 30 days before the BigGo change that began the daily run of the
#     Nov 11 price (before Nov 11 00:00 for a long-running price). Brief dips
#     inside the run itself are part of the Double 11 sale, not the window.
tw <- function(day, time) as.POSIXct(paste(day, time), tz = "Asia/Taipei")
intraday_low <- listings |>
  select(platform, product_id, nov11_price, low_30, start_day, standing) |>
  inner_join(changes_2026 |> select(platform, product_id, changed_at, price),
             by = c("platform", "product_id"), relationship = "many-to-many") |>
  mutate(changed_at = as.POSIXct(changed_at, tz = "Asia/Taipei",
                                 format = "%Y-%m-%d %H:%M")) |>
  arrange(platform, product_id, changed_at) |>
  group_by(platform, product_id, nov11_price, low_30) |>
  mutate(closes = if (first(standing)) tw(event_day, "00:00") else
                    max(changed_at[changed_at <= tw(first(start_day), "15:07")]),
         opens = closes - as.difftime(30, units = "days")) |>
  summarize(
    at_open = last(price[changed_at <= opens]),               # in effect at the start
    inside  = min(price[changed_at > opens & changed_at < closes], Inf),
    .groups = "drop"
  ) |>
  mutate(low_any_time = pmin(at_open, inside, na.rm = TRUE))

intraday_low |> filter(!is.finite(low_any_time))  # 0 rows
changes_2026 |> filter(is.na(as.POSIXct(changed_at, tz = "Asia/Taipei",
                                        format = "%Y-%m-%d %H:%M")))  # 0 rows

checks$intraday <- intraday_low |>
  summarize(average = mean(1 - nov11_price / low_any_time),
            share = share_real(1 - nov11_price / low_any_time),
            lower_than_1507 = sum(low_any_time < low_30))

# (c) Only listings whose BigGo record starts in September. For the others it
#     starts in mid-October: mostly BigGo recorded no change inside 2026's
#     window, so the daily record starts on our first scrape that confirms
#     BigGo's price (Oct 19 or 20; data/README.md).
checks$short_record <- listings |>
  filter(first_day >= as.Date("2026-10-01")) |>
  summarize(n = n(), standing = sum(standing),
            min_days = min(days_30), max_days = max(days_30))
checks$full_history <- listings |>
  filter(first_day < as.Date("2026-10-01")) |>
  summarize(n = n(), overstated = mean(overstated),
            share = share_real(real_low), share_regular = share_real(real_regular))

# (d) Without the listings whose BigGo title names a different variant
flagged <- changes_2026 |>
  filter(str_detect(coalesce(note, ""), "Variant in BigGo title")) |>
  distinct(platform, product_id)
checks$no_flagged <- listings |>
  anti_join(flagged, by = c("platform", "product_id")) |>
  summarize(n = n(), overstated = mean(overstated), share = share_real(real_low))

# (e) The course's listing-level bootstrap (infer), for the average overstatement
set.seed(2026)
checks$listing_boot <- listings |>
  specify(response = overstated) |>
  generate(reps = 1000, type = "bootstrap") |>
  calculate(stat = "mean") |>
  get_confidence_interval(level = 0.95, type = "percentile")

# (e2) Only the 100 listings whose price changed in the 30 days before Nov 11
#      (no long-running prices set to 0), with the same product bootstrap
changed_stats <- function(data) {
  data |>
    filter(!standing) |>
    summarize(n = n(), average = mean(real_low), share = share_real(real_low),
              overstated = mean(overstated))
}
checks$changed <- changed_stats(listings)
checks$changed_ci <- boot_listings |>
  group_by(replicate) |>
  group_modify(~ changed_stats(.x)) |>
  ungroup() |>
  summarize(across(c(average, share, overstated),
                   list(lower = ~ quantile(.x, 0.025), upper = ~ quantile(.x, 0.975))))

# (f) 2025: the same benchmarks for every listing BigGo priced on Nov 11
#     (all listings, not only advertised ones: 2025 has no crossed-out prices)
bench_2025 <- price_benchmarks(biggo, "2025")
checks$by_year <- bind_rows(`2025` = bench_2025, `2026` = bench_2026, .id = "year") |>
  filter(!is.na(low_30), !is.na(regular)) |>   # 1 listing in 2025 starts inside its window
  mutate(real_low = 1 - nov11_price / low_30,
         real_regular = 1 - nov11_price / regular) |>
  group_by(year) |>
  summarize(n = n(), standing = mean(standing),
            low_average = mean(real_low), low_share = share_real(real_low),
            regular_average = mean(real_regular), regular_share = share_real(real_regular))

checks$n_2025 <- c(priced = nrow(bench_2025), used = sum(!is.na(bench_2025$low_30)))

# How the Nov 11 prices began: standing for 30+ days, or new in the 30 days before
checks$start <- listings |>
  mutate(when = case_when(standing & start_day < as.Date("2026-09-01") ~ "before Sep",
                          standing ~ "standing",
                          start_day >= as.Date("2026-11-01") ~ "Nov 1-11",
                          TRUE ~ "Oct 13-31")) |>
  count(when)

# (g) BigGo against our own scrapes on every day both exist, Oct 19 to Nov 11
#     (the instructor's fourth point)
checks$biggo_vs_scrapes <- scrapes |>
  filter(slot == "15:07", date <= event_day) |>
  inner_join(select(biggo, date, platform, product_id, price),
             by = c("date", "platform", "product_id")) |>
  group_by(platform = "all") |>
  summarize(days = n(), match = mean(price == lowest_shown_price)) |>
  bind_rows(
    scrapes |>
      filter(slot == "15:07", date <= event_day) |>
      inner_join(select(biggo, date, platform, product_id, price),
                 by = c("date", "platform", "product_id")) |>
      group_by(platform) |>
      summarize(days = n(), match = mean(price == lowest_shown_price))
  )

# (h) Our own scraped Nov 11 price instead of BigGo's for the 5 listings where
#     the two differ
checks$scraped_price <- listings |>
  summarize(new_lows = sum(1 - lowest_shown_price / low_30 > 0),
            share = share_real(1 - lowest_shown_price / low_30))

# (i) The US/California question from Milestone 3: was the crossed-out price
#     ever charged between Sep 1 and Nov 10?
checks$charged_before <- listings |>
  select(platform, product_id, original_price) |>
  inner_join(filter(biggo, date >= as.Date("2026-09-01"), date < event_day),
             by = c("platform", "product_id")) |>
  group_by(platform, product_id) |>
  summarize(charged = any(price >= first(original_price)), .groups = "drop") |>
  summarize(n = sum(charged), of = n())

# (j) The platform gap with our own scraped prices. Our scrapes start Oct 19,
#     so compare BigGo and the scrapes on the same window days only.
scraped_window <- listings |>
  mutate(window_end = if_else(standing, event_day, start_day)) |>
  select(platform, product_id, category, window_end, nov11_price,
         nov11_scraped = lowest_shown_price) |>
  inner_join(scrapes |>
               filter(slot == "15:07") |>
               select(date, platform, product_id, scraped = lowest_shown_price) |>
               inner_join(select(biggo, date, platform, product_id, biggo_price = price),
                          by = c("date", "platform", "product_id")),
             by = c("platform", "product_id")) |>
  filter(date >= window_end - 30, date < window_end) |>
  group_by(platform, product_id, category, nov11_price, nov11_scraped) |>
  summarize(low_scraped = min(scraped), low_biggo = min(biggo_price), .groups = "drop")

# PChome coefficient for the real discount, given a Nov 11 price and a low
pchome_gap <- function(data, price, low) {
  data$real <- 1 - data[[price]] / data[[low]]
  coef(lm(real ~ platform + category, data = data))[["platformpchome"]]
}
checks$scraped_window <- tibble(
  listings = nrow(scraped_window),
  pchome_biggo = pchome_gap(scraped_window, "nov11_price", "low_biggo"),
  pchome_scraped = pchome_gap(scraped_window, "nov11_scraped", "low_scraped"),
  pchome_biggo_lower = sum(scraped_window$platform == "pchome" &
                             scraped_window$low_biggo < scraped_window$low_scraped),
  momo_biggo_lower = sum(scraped_window$platform == "momo" &
                           scraped_window$low_biggo < scraped_window$low_scraped)
)

# (k) A literal reading of the EU rule for long-running prices: compare with
#     the 30 days before the price began, where BigGo shows any of those days
checks$standing_literal <- listings |>
  filter(standing) |>
  select(platform, product_id, start_day, nov11_price) |>
  inner_join(select(biggo, date, platform, product_id, price),
             by = c("platform", "product_id")) |>
  filter(date >= start_day - 30, date < start_day) |>
  group_by(platform, product_id, nov11_price) |>
  summarize(low_before = min(price), .groups = "drop") |>
  summarize(n = n(), lower_before = sum(low_before < nov11_price),
            higher_before = sum(low_before > nov11_price))

# (l) How often the same crossed-out price was shown on every scraped day
#     up to Nov 11 (a standing reference price, not a Double 11 announcement)
checks$same_crossed_out <- scrapes |>
  filter(slot == "15:07", date <= event_day) |>
  semi_join(listings, by = c("platform", "product_id")) |>
  group_by(platform, product_id) |>
  summarize(same_every_day = all(!is.na(original_price)) &
              n_distinct(original_price) == 1, .groups = "drop") |>
  summarize(n = sum(same_every_day))

# Why 13 advertised listings have no BigGo price on Nov 11
checks$no_biggo <- advertised_all |>
  anti_join(listings, by = c("platform", "product_id")) |>
  left_join(select(status_2026, platform, product_id, status, last_point_tw),
            by = c("platform", "product_id")) |>
  count(status)

checks
