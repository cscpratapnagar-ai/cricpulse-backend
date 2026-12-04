package com.cricket.platform;

import com.cricket.platform.tournament.TournamentMatchdayReadinessController;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.annotation.Import;
import org.springframework.scheduling.annotation.EnableScheduling;

@SpringBootApplication
@EnableScheduling
@Import(TournamentMatchdayReadinessController.class)
public class CricketPlatformApplication {
    public static void main(String[] args) {
        SpringApplication.run(CricketPlatformApplication.class, args);
    }
}
