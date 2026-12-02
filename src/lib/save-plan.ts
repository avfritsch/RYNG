import { supabase } from './supabase.ts';
import type { StationConfig } from '../types/timer.ts';

export interface NewPlan {
  name: string;
  description: string;
  stations: StationConfig[];
  rounds: number;
  roundPause: number;
}

/** Save a one-day plan (e.g. a quick training from the config screen) to the database. */
export async function savePlan(plan: NewPlan): Promise<string> {
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) throw new Error('Nicht eingeloggt');

  const { data: planRow, error: planErr } = await supabase
    .from('plans')
    .insert({ name: plan.name, description: plan.description, user_id: user.id, is_system: false })
    .select()
    .single();
  if (planErr) throw planErr;

  const { data: dayRow, error: dayErr } = await supabase
    .from('plan_days')
    .insert({
      plan_id: planRow.id,
      label: 'Tag 1',
      focus: plan.name,
      sort_order: 0,
      rounds: plan.rounds,
      round_pause: plan.roundPause,
      warmup_pause: 10,
    })
    .select()
    .single();
  if (dayErr) throw dayErr;

  const exercises = plan.stations.map((s, i) => ({
    day_id: dayRow.id,
    name: s.name,
    muscle_groups: s.muscleGroups ?? [],
    howto: s.howto || null,
    speech_name: s.speechName ?? null,
    illustration_key: s.illustrationKey ?? null,
    track_weight: s.trackWeight ?? false,
    library_exercise_id: s.libraryExerciseId ?? null,
    is_warmup: s.isWarmup,
    work_seconds: s.workSeconds,
    pause_seconds: s.pauseSeconds,
    sort_order: i,
  }));

  const { error: exErr } = await supabase.from('plan_exercises').insert(exercises);
  if (exErr) throw exErr;

  return planRow.id;
}
